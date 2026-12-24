#!/usr/bin/env python3
"""The usageImports test's manifests and checks of `lake usage-imports` (INTERFACE.md, revision 17).

Module names are written as Lean writes them: dotted, with `«»` around a component that holds a dot.

  fixture.py wide MANIFEST READSETS K
      A manifest and read sets with no compile behind them: K modules with no import, and W.Top, analyzed, which
      imports and reads each of them (the scale of a module with thousands of imports).
  fixture.py chunk OUT MODULE...
      The chunk manifest of MODULE... (names of the test, as Lean writes them), from the records Lake
      packed in .lake/build/lib/lean (`X.usepack`): each module's `.usage` and `.resolved` sidecar paths, the path of a
      `DIGESTS` file written for it under digests/ (machcsl-riscv's form: `usage` and `resolved` entries
      `<sha256>:<size>`), and the `.usage`'s `moduleDigest`.
  fixture.py manifest OUT ANALYZED MODULE...
      The analysis manifest of MODULE..., every one a `module` entry with `isModule` and the effective imports of its
      source's header, as `lean --deps-json` gives them (`Lean.Elab.HeaderSyntax.imports`: the two `Init` entries of a
      file without `prelude`, then each import, `public` for every import of a legacy file); ANALYZED is a
      comma-separated list of the analyzed ones.
  fixture.py header OUT MODULE IMPORT...
      Rewrites MODULE's entry in the analysis manifest OUT: its imports become the `Init` entries and IMPORT...
  fixture.py pin OUT MODULE IMPORT REASON
      Adds `{module: IMPORT, reason: REASON}` to the `keep` list of MODULE's entry in the analysis manifest OUT.
  fixture.py export OUT MODULE IMPORT...
      Adds IMPORT... to the `exports` list of MODULE's entry in the analysis manifest OUT.
  fixture.py rootscope RS MODULE
      Adds to MODULE's read set in the read-sets file RS a provided scope of the root namespace (the name `[]`), as
      a namespace-keyed entry of a declaration outside any namespace gives.
  fixture.py plain DIR MODULE [version=N] [noskip]
      Writes MODULE's `.usage` and `.resolved` as plain files DIR/<last component>.usage and .resolved, the `.usage`
      with its `version` replaced by N, or its `noskip` set, and prints a chunk row of that module for them, with the
      digests as literal strings.
  fixture.py verdict DIR ROW LINE [other]
      The chunk row ROW (JSON, as `plain` prints it) bound instead to a DIGESTS file DIR/<last component>.digests.json
      of its records, with a `verdict` as machcsl-riscv's gate writes one (#5063, `usage_verdict verdict SPEC OUT`):
      DIR/<last component>.verdict holds LINE (`keep` or `compile: <reason>`), and DIR/<last component>.spec.json the
      spec, whose `module` is the module's name in Lean's string form and whose `entry` gives the digests of the
      records and of the DIGESTS file. With `other`, the spec's `usage` digest is another record's. Prints the row.
  fixture.py expect REPORT STATUS ANALYZED [ROW...]
      Checks the report: its status, its analyzed count, that every name in it is a component array, and each ROW:
      `MODULE [status=S] remove=A,B replace=-C,+X<C+D,... keep=I/C/WHY[/CONSUMER],... pinned=P,...`, where an
      absent field means empty (`replace` empty: no replacement; the row's status then follows from remove and
      replace), `-C` drops C and `+X<C+D` adds X in place of C and D, and a carried C or a WHY `*` accepts any.
      Lists compare as sets.
  fixture.py vexpect VERIFICATION STATUS [ROW...]
      Checks the output of `verify`: its version (3) and INTERFACE.md revision (35) and status, that every digest in
      it is `<sha256>:<size>`, that it
      records the environment and the inputs, that its rounds of removals come before its rounds of replacements, and
      each ROW: `MODULE remove=R replace=P` (each `verified`, `dropped`, `invalid`, `unverified` or `none`; absent
      means `none`; a verified edit carries its patch, a dropped, invalid or unverified one a reason), `plant=detected`,
      `determinism=ok`, or
      `determinism=differs:OWNER,...` (a module, dotted, or a file's path).
  fixture.py vrecord VERIFICATION NAME VALUE FILE
      Checks that the output of `verify` records the inherited environment variable NAME with the digest of VALUE,
      and the input FILE (a path relative to the workspace) with its digest.
  fixture.py vapplied VERIFICATION
      Checks that every patch of the output of `verify` is applied: the file it edits has its `after` digest.
  fixture.py dup REPORT MODULE IMPORT
      Adds to the report a second row of MODULE that removes IMPORT (dotted).
  fixture.py errors REPORT MODULE TEXT
      Checks that the read sets or the report at REPORT have an error row of MODULE (`-`: of no module) whose reason
      contains TEXT.
  fixture.py set FILE MODULE KEY JSON
      Sets field KEY (`a.b` for a nested one) of MODULE's row in the manifest or read-sets file FILE to the JSON value.
  fixture.py settop FILE KEY JSON
      Sets the top-level field KEY of FILE to the JSON value.
  fixture.py foreign RS MODULE NEW
      Adds to the read-sets file RS a copy of MODULE's row named NEW (dotted).
  fixture.py index RS MODULE WHICH
      Sets MODULE's `classes` in RS to one index: `first` (0), `last`, `size` (the table's size, out of range), `neg`
      (-1) or `frac` (0.5); or, for `pair1` and `pair3`, its `scopes` to a malformed pair of one or three indices.
  fixture.py addheader RS MODULE NAME
      Adds NAME (dotted) to the `headers` of MODULE's read set in the read-sets file RS, and to its names table.
  fixture.py rootread RS MODULE
      Adds the root namespace `[]` to MODULE's `reads` in the read-sets file RS: a module position, which no reader
      may take as a name.
  fixture.py hasroot RS MODULE
      Checks that MODULE's read set in the read-sets file RS reads a scope of the root namespace.
  fixture.py hasscope RS MODULE NS
      Checks that MODULE's read set in the read-sets file RS reads a scope of the namespace NS (dotted), of any extension.
  fixture.py hasstate RS MODULE EXT
      Checks that MODULE's read set in the read-sets file RS reads the whole state of the extension EXT (dotted, its
      user name: a private extension's `_private.<module>.0.` prefix is dropped).
  fixture.py attributes RS MODULE [DECLARER,...]
      Checks that MODULE's read set in the read-sets file RS gives non-local attributes to declarations of exactly the
      modules DECLARER,... (dotted; none if absent), all placed in a module (`attributesToolchain` false).
  fixture.py keeps REPORT MODULE IMPORT...
      Checks that MODULE's row of REPORT keeps each IMPORT (dotted): neither its plain removals nor its replacement
      drop it. Prints the row's proposals.
"""
import glob
import hashlib
import json
import os
import re
import sys

LIB = os.path.join('.lake', 'build', 'lib', 'lean')
INIT = [{'module': ['Init'], 'all': False, 'public': True, 'meta': False},
        {'module': ['Init'], 'all': False, 'public': True, 'meta': True}]


def comps(name):
    """The components of a module name in Lean's string form: dotted, a component that holds a dot in `«»`."""
    out, i = [], 0
    while i < len(name):
        if name[i] == '«':
            j = name.index('»', i)
            out.append(name[i + 1:j])
            i = j + 1
        else:
            j = name.find('.', i)
            j = len(name) if j < 0 else j
            out.append(name[i:j])
            i = j
        if i < len(name):
            assert name[i] == '.', name
            i += 1
    return out


def part(pack_path, tag):
    """Part TAG (k, u or v) of the pack at PACK_PATH (`Lake.UsagePack`)."""
    with open(pack_path, 'rb') as f:
        data = f.read()
    nl = data.index(b'\n')
    words = data[:nl].decode().split(' ')
    assert words[:2] == ['lake-usepack', '1'], words
    off = nl + 1
    for w in words[2:]:
        t, rest = w.split('=', 1)
        if rest == '-':
            if t == tag:
                raise SystemExit(f'{pack_path} holds no part {tag}')
            continue
        n = int(rest.split(':', 1)[0])
        if t == tag:
            return data[off:off + n]
        off += n
    raise SystemExit(f'{pack_path} has no part {tag}')


def digest(data):
    """A digest as machcsl-riscv's lean_messages.py `file_digest` writes one."""
    return f'{hashlib.sha256(data).hexdigest()}:{len(data)}'


def stem(mod):
    """MODULE's records' path without extension: under the root package's build directory, or else under that of a
    package one directory down (a path dependency's)."""
    path = os.path.join(LIB, *comps(mod))
    if os.path.exists(path + '.usepack'):
        return path
    found = sorted(glob.glob(os.path.join('*', LIB, *comps(mod)) + '.usepack'))
    return found[0][:-len('.usepack')] if found else path


def records(mod):
    pack = stem(mod) + '.usepack'
    return part(pack, 'u'), part(pack, 'v')


def chunk_entry(mod):
    usage, resolved = records(mod)
    os.makedirs('digests', exist_ok=True)
    path = os.path.join('digests', mod + '.json')
    with open(path, 'w') as f:
        json.dump({'olean': 'not read', 'resolved': digest(resolved), 'usage': digest(usage)}, f)
    return {'name': comps(mod), 'usage': stem(mod) + '.usage', 'resolved': stem(mod) + '.resolved',
            'digests': path, 'moduleDigest': json.loads(usage)['moduleDigest']}


def header(mod):
    """`isModule` and the effective imports of MODULE's header, as `Lean.Elab.HeaderSyntax.imports` makes them. Its
    source is under the first directory of FIXTURE_SRC (`:`-separated, default `.`) that has it."""
    is_module, prelude, out = False, False, []
    paths = [os.path.join(d, *comps(mod)) + '.lean' for d in os.environ.get('FIXTURE_SRC', '.').split(':')]
    with open(next((p for p in paths if os.path.exists(p)), paths[0])) as f:
        for line in f:
            words = line.split('--', 1)[0].split()
            if not words:
                continue
            if words == ['module']:
                is_module = True
            elif words == ['prelude']:
                prelude = True
            elif 'import' in words:
                i = words.index('import')
                flags, rest = words[:i], words[i + 1:]
                assert set(flags) <= {'public', 'meta'} and len(rest) in (1, 2), line
                out.append({'module': comps(rest[-1]), 'all': len(rest) == 2 and rest[0] == 'all',
                            'public': 'public' in flags or not is_module, 'meta': 'meta' in flags})
            else:
                break
    return is_module, ([] if prelude else INIT) + out


def write(path, value):
    with open(path, 'w') as f:
        json.dump(value, f, indent=1)


def is_name(v):
    return isinstance(v, list) and v and all(isinstance(c, (str, int)) and not isinstance(c, bool) for c in v)


def dotted(v):
    assert is_name(v), f'not a component array: {v!r}'
    return '.'.join(f'«{c}»' if isinstance(c, str) and '.' in c else str(c) for c in v)


def expect(argv):
    report = json.load(open(argv[0]))
    assert report['version'] == 1, report['version']
    assert report['status'] == argv[1], (report['status'], report.get('errors'))
    assert report['analyzed'] == int(argv[2]), report['analyzed']
    assert len(report['modules']) == int(argv[2]), report['modules']
    rows = {dotted(r['name']): r for r in report['modules']}
    for r in report['modules']:
        assert r['status'] in ('clean', 'findings', 'unsupported'), r
        for p in r['pinned']:
            dotted(p['import'])
            assert isinstance(p['reason'], str), p
        for n in r['remove']:
            dotted(n)
        rep = r['replace']
        if rep is not None:
            assert rep['remove'] or rep['add'], f'an empty replacement: {r}'
            for n in rep['remove']:
                dotted(n)
            for a in rep['add']:
                dotted(a['import'])
                for n in a['replaces']:
                    assert n in rep['remove'], f'{dotted(a["import"])} replaces an import it does not drop: {r}'
        for k in r['keep']:
            dotted(k['import'])
            dotted(k['carries'])
            assert k['why'] in ('read', 'consumer', 'unrecorded', 'exported', 'unchanged', 'order'), k
            assert (k['consumer'] is None) == (k['why'] not in ('consumer', 'order')), k
            if k['consumer'] is not None:
                dotted(k['consumer'])
        names = [dotted(n) for n in r['remove']] + [dotted(k['import']) for k in r['keep']]
        if rep is not None:
            names += [dotted(n) for n in rep['remove']] + [dotted(a['import']) for a in rep['add']]
        assert 'Init' not in names, f'{dotted(r["name"])} lists Init: {r}'
    failed = 0
    for spec in argv[3:]:
        mod = spec.split(' ')[0]
        r = rows.get(mod)
        try:
            assert r is not None, f'no row of {mod}'
            check_row(r, spec)
            print(f'ok {spec}')
        except AssertionError as e:
            failed += 1
            print(f'FAILED {spec}: {e}')
            print(f'  row: {json.dumps(r)}')
            for rs in sorted(f for f in os.listdir('.') if f.startswith('rs') and f.endswith('.json')):
                d = json.load(open(rs))
                for m in d.get('modules', []):
                    if dotted(m['name']) == mod:
                        names = d.get('names', [])
                        m = dict(m, **{k: [dotted(names[i]) if names[i] else '[]' for i in m[k]]
                                       for k in ('imports', 'closure', 'reads', 'headers', 'states', 'classes')
                                       if isinstance(m.get(k), list) and all(isinstance(i, int) for i in m[k])})
                        print(f'  read set ({rs}): {json.dumps(m)}')
            try:
                u = json.loads(records(mod)[0])
                for k in ('used', 'found', 'readDecls', 'readModules', 'readHeaders', 'extra', 'readStates'):
                    print(f'  .usage {k}: {json.dumps(u.get(k))[:2000]}')
            except (Exception, SystemExit) as err:
                print(f'  no .usage of {mod}: {err}')
    assert failed == 0, f'{failed} rows failed'
    print(f'ok status {argv[1]}, {argv[2]} analyzed')


def check_row(r, spec):
    mod, *fields = spec.split(' ')
    want = {'status': None, 'remove': '', 'replace': '', 'keep': '', 'pinned': '', 'incomplete': '', 'unchanged': ''}
    for f in fields:
        k, v = f.split('=', 1)
        want[k] = v
    got_remove = sorted(dotted(n) for n in r['remove'])
    exp_remove = sorted(x for x in want['remove'].split(',') if x)
    assert got_remove == exp_remove, f'{mod}: remove {got_remove}, expected {exp_remove}'
    rep = r['replace']
    got_replace = [] if rep is None else sorted(
        ['-' + dotted(n) for n in rep['remove']] +
        ['+' + dotted(a['import']) + '<' + '+'.join(sorted(dotted(n) for n in a['replaces'])) for a in rep['add']])
    exp_replace = sorted(x if x.startswith('-') else
                         '<'.join([x.split('<')[0], '+'.join(sorted(x.split('<')[1].split('+')))])
                         for x in want['replace'].split(',') if x)
    assert got_replace == exp_replace, f'{mod}: replace {got_replace}, expected {exp_replace}'
    got_keep = {dotted(k['import']): k for k in r['keep']}
    exp_keep = [x.split('/') for x in want['keep'].split(',') if x]
    assert sorted(got_keep) == sorted(x[0] for x in exp_keep), \
        f'{mod}: keep {sorted(got_keep)}, expected {[x[0] for x in exp_keep]}'
    for x in exp_keep:
        k = got_keep[x[0]]
        if x[1] != '*':
            assert dotted(k['carries']) == x[1], f'{mod}: keep {x[0]} carries {dotted(k["carries"])}, expected {x[1]}'
        if x[2] != '*':
            assert k['why'] == x[2], f'{mod}: keep {x[0]} why {k["why"]}, expected {x[2]}'
        if len(x) > 3:
            assert k['consumer'] is not None and dotted(k['consumer']) == x[3], \
                f'{mod}: keep {x[0]} consumer {k["consumer"]}, expected {x[3]}'
    got_pinned = sorted(dotted(p['import']) for p in r['pinned'])
    exp_pinned = sorted(x for x in want['pinned'].split(',') if x)
    assert got_pinned == exp_pinned, f'{mod}: pinned {got_pinned}, expected {exp_pinned}'
    if r.get('status') != 'unsupported':
        assert (r.get('incomplete') is not None) == (want['incomplete'] == 'yes'), \
            f'{mod}: incomplete {r.get("incomplete")!r}, expected {"a reason" if want["incomplete"] else "none"}'
        assert (r.get('unchanged') is not None) == (want['unchanged'] == 'yes'), \
            f'{mod}: unchanged {r.get("unchanged")!r}, expected {"a reason" if want["unchanged"] else "none"}'
    status = want['status'] or ('findings' if exp_remove or exp_replace else 'clean')
    assert r['status'] == status, f'{mod}: status {r["status"]}, expected {status}'


def owner(d):
    return dotted(d['name']) if d.get('name') is not None else d['path']


def vexpect(argv):
    v = json.load(open(argv[0]))
    assert v['version'] == 3, v['version']
    assert v['revision'] == 35, v.get('revision')
    assert v['status'] == argv[1], (v['status'], v.get('errors'), v.get('rows'))
    digest_re = re.compile(r'^[0-9a-f]{64}:[0-9]+$')
    assert set(v['source']) == {'dir', 'commit', 'dirty'}, v['source']
    assert v['toolchain']['githash'] == v['githash'], v['toolchain']
    names = [os.path.basename(f['path']) for f in v['toolchain']['files']]
    assert 'lean' in names and 'lake' in names, f'the toolchain digests lack lean or lake: {names}'
    for f in v['toolchain']['files']:
        assert digest_re.match(f['digest']), f
    assert isinstance(v['environment']['lake'], list), v['environment']
    assert isinstance(v['inputs']['files'], list), v['inputs']
    for k in ('report', 'manifest'):
        with open(v['inputs'][k]['path'], 'rb') as f:
            assert digest(f.read()) == v['inputs'][k]['digest'], f'the verification binds another {k}: {v["inputs"][k]}'
    outputs = [m['outputs'] for m in v['baseline']['modules']] + \
        [m['outputs'] for r in v['rounds'] for m in r['built']]
    for o in outputs:
        for k, d in o.items():
            assert digest_re.match(d), f'not a digest: {k}: {d!r}'
    # Within each pass (a pass after a restored build that made verified proposals invalid tries the others again),
    # the rounds of removals come before the rounds of replacements, and the passes are in order
    kinds = [(r.get('pass', 1), r['kind']) for r in v['rounds']]
    assert kinds == sorted(kinds, key=lambda pk: (pk[0], pk[1] != 'removals')), f'rounds out of order: {kinds}'
    rows = {dotted(r['name']): r for r in v['rows']}
    for r in v['rows']:
        verified = 'verified' in (r['remove'], r['replace'])
        assert (r['patch'] is not None) == verified, f'{dotted(r["name"])}: patch {r["patch"]}'
        if verified:
            assert digest_re.match(r['patch']['before']) and digest_re.match(r['patch']['after']), r['patch']
    for spec in argv[2:]:
        if spec == 'plant=detected':
            assert v['plant'] is not None and v['plant']['detected'], v['plant']
            print(f'ok plant {dotted(v["plant"]["module"])} detected in {v["plant"]["outputs"]}')
            continue
        if spec.startswith('determinism='):
            got = sorted({owner(d) for d in v['determinism']['differ']})
            if spec == 'determinism=ok':
                assert v['determinism']['build'] == 0 and not got, v['determinism']
            else:
                assert got == sorted(spec.split(':', 1)[1].split(',')), v['determinism']
            print(f'ok {spec}')
            continue
        mod, *fields = spec.split(' ')
        want = {'remove': 'none', 'replace': 'none'}
        for f in fields:
            k, val = f.split('=', 1)
            want[k] = val
        r = rows.get(mod)
        assert r is not None, f'no row of {mod}'
        assert (r['remove'], r['replace']) == (want['remove'], want['replace']), \
            f'{mod}: remove {r["remove"]}, replace {r["replace"]} ({r["reason"]}), expected {want}'
        failed = {'dropped', 'invalid', 'unverified'} & set(want.values())
        assert (r['reason'] is None) == (not failed), r
        print(f'ok {spec}' + (f' ({r["reason"]})' if r['reason'] else ''))
    print(f'ok verification {argv[1]}: {len(v["rounds"])} rounds')


def vrecord(path, name, value, file):
    v = json.load(open(path))
    inherited = {e['name']: e['digest'] for e in v['environment']['inherited']}
    assert inherited.get(name) == digest(value.encode()), f'{name}: {inherited.get(name)}'
    files = {e['path']: e['digest'] for e in v['inputs']['files']}
    with open(file, 'rb') as f:
        assert files.get(file) == digest(f.read()), f'{file}: {files.get(file)}, inputs {sorted(files)}'
    print(f'ok the verification records {name} and {file}')


def vapplied(path):
    v = json.load(open(path))
    patches = [r['patch'] for r in v['rows'] if r['patch'] is not None]
    assert patches, 'no patch'
    for p in patches:
        with open(os.path.join(v['source']['dir'], p['file']), 'rb') as f:
            got = digest(f.read())
        assert got == p['after'], f'{p["file"]}: {got}, expected {p["after"]}'
        print(f'ok {p["file"]} is the verified edit')


def wide(manifest, readsets, k):
    """A manifest and its read sets with no compile behind them: K modules W.L<i> with no import, and W.Top, analyzed,
    which imports all of them and reads each. Nothing can be removed, so the analysis is clean; its cost is what it
    takes to see that for one module with K imports (main's umbrella modules have thousands)."""
    leaves = [['W', f'L{i}'] for i in range(k)]
    top = ['W', 'Top']
    imp = lambda m: {'module': m, 'all': False, 'public': True, 'meta': False}
    write(manifest, {'version': 1, 'modules': [{'name': m, 'kind': 'module', 'isModule': False, 'analyze': False,
                                                 'imports': []} for m in leaves] +
                     [{'name': top, 'kind': 'module', 'isModule': False, 'analyze': True,
                       'imports': [imp(m) for m in leaves]}]})
    names = leaves + [top]
    def row(i, imports, closure, reads):
        return {'name': names[i], 'usageDigest': 'x', 'resolvedDigest': 'x', 'moduleDigest': 'x', 'incomplete': None,
                'verdict': None, 'complete': True, 'imports': imports, 'closure': closure, 'reads': reads,
                'readAll': False, 'states': [], 'scopes': [], 'classes': [], 'headers': [],
                'provides': {'states': [], 'scopes': [], 'classes': [], 'attributes': [], 'attributesToolchain': False}}
    every = list(range(k))
    write(readsets, {'version': 1, 'names': names, 'errors': [],
                     'modules': [row(i, [], [], []) for i in range(k)] + [row(k, every, every, every)]})


def main(argv):
    cmd = argv[0]
    if cmd == 'wide':
        wide(argv[1], argv[2], int(argv[3]))
    elif cmd == 'chunk':
        write(argv[1], {'version': 1, 'modules': [chunk_entry(m) for m in argv[2:]]})
    elif cmd == 'manifest':
        analyzed = set(argv[2].split(',')) if argv[2] else set()
        mods = []
        for m in argv[3:]:
            is_module, imports = header(m)
            mods.append({'name': comps(m), 'kind': 'module', 'isModule': is_module, 'analyze': m in analyzed,
                         'imports': imports})
        write(argv[1], {'version': 1, 'modules': mods})
    elif cmd == 'rootread':
        d = json.load(open(argv[1]))
        d['names'].append([])
        for m in d['modules']:
            if m['name'] == comps(argv[2]):
                m['reads'].append(len(d['names']) - 1)
        json.dump(d, open(argv[1], 'w'))
    elif cmd == 'hasscope':
        d = json.load(open(argv[1]))
        m = next(m for m in d['modules'] if dotted(m['name']) == argv[2])
        hits = [dotted(d['names'][e]) for e, ns in m['scopes'] if d['names'][ns] == comps(argv[3])]
        assert hits, f'{argv[2]} reads no scope of {argv[3]}'
        print(f'ok {argv[2]} reads the scope {argv[3]} of {hits}')
    elif cmd == 'attributes':
        d = json.load(open(argv[1]))
        m = next(m for m in d['modules'] if dotted(m['name']) == argv[2])
        got = sorted(dotted(d['names'][k]) for k in m['provides']['attributes'])
        want = sorted(x for x in (argv[3] if len(argv) > 3 else '').split(',') if x)
        assert got == want, f'{argv[2]} gives attributes to declarations of {got}, expected {want}'
        assert m['provides']['attributesToolchain'] is False, m['provides']
        print(f'ok {argv[2]} gives attributes to declarations of {got}')
    elif cmd == 'keeps':
        r = json.load(open(argv[1]))
        row = next((x for x in r['modules'] if dotted(x['name']) == argv[2]), None)
        assert row is not None, f'no row of {argv[2]}'
        dropped = [dotted(n) for n in row['remove']]
        if row['replace'] is not None:
            dropped += [dotted(n) for n in row['replace']['remove']]
        for imp in argv[3:]:
            assert imp not in dropped, f'{argv[2]} drops {imp}: {row}'
        print(f'ok {argv[2]} keeps {", ".join(argv[3:])}; drops {dropped}')
    elif cmd == 'hasstate':
        d = json.load(open(argv[1]))
        m = next(m for m in d['modules'] if dotted(m['name']) == argv[2])
        def user(n):
            return n[n.index(0) + 1:] if n[:1] == ['_private'] and 0 in n else n
        states = [user(d['names'][i]) for i in m['states']]
        assert comps(argv[3]) in states, f'{argv[2]} reads no whole state of {argv[3]}: {[dotted(s) for s in states]}'
        print(f'ok {argv[2]} reads the whole state of {argv[3]}')
    elif cmd == 'hasroot':
        d = json.load(open(argv[1]))
        hits = [(m['name'], d['names'][e]) for m in d['modules'] if dotted(m['name']) in argv[2:]
                for e, ns in m['scopes'] if d['names'][ns] == []]
        assert hits, f'none of {argv[2:]} reads a scope of the root namespace'
        for n, e in hits:
            print(f'ok {dotted(n)} reads the root scope of {dotted(e)}')
    elif cmd == 'rootscope':
        d = json.load(open(argv[1]))
        d['names'].append([])
        root = len(d['names']) - 1
        d['names'].append(['Test', 'rootScopedExt'])
        ext = len(d['names']) - 1
        for m in d['modules']:
            if m['name'] == comps(argv[2]):
                m['provides']['scopes'].append([ext, root])
        json.dump(d, open(argv[1], 'w'))
    elif cmd == 'export':
        d = json.load(open(argv[1]))
        for e in d['modules']:
            if e['name'] == comps(argv[2]):
                e.setdefault('exports', []).extend(comps(i) for i in argv[3:])
        write(argv[1], d)
    elif cmd == 'pin':
        d = json.load(open(argv[1]))
        for e in d['modules']:
            if e['name'] == comps(argv[2]):
                e.setdefault('keep', []).append({'module': comps(argv[3]), 'reason': argv[4]})
        write(argv[1], d)
    elif cmd == 'header':
        d = json.load(open(argv[1]))
        for e in d['modules']:
            if e['name'] == comps(argv[2]):
                e['imports'] = INIT + [{'module': comps(i), 'all': False, 'public': True, 'meta': False}
                                       for i in argv[3:]]
        write(argv[1], d)
    elif cmd == 'plain':
        d, mod = argv[1], argv[2]
        usage, resolved = records(mod)
        for opt in argv[3:]:
            if opt.startswith('version='):
                usage, n = re.subn(rb'"version":[0-9]+}$', b'"version":' + opt[8:].encode() + b'}', usage)
                assert n == 1, 'the .usage does not end in its version'
            elif opt == 'noskip':
                usage, n = re.subn(rb'"noskip":false', b'"noskip":true', usage)
                assert n == 1, 'the .usage has no "noskip":false'
            else:
                raise SystemExit(f'unknown option {opt}')
        os.makedirs(d, exist_ok=True)
        base = os.path.join(d, comps(mod)[-1])
        with open(base + '.usage', 'wb') as f:
            f.write(usage)
        with open(base + '.resolved', 'wb') as f:
            f.write(resolved)
        print(json.dumps({'name': comps(mod), 'usage': base + '.usage', 'resolved': base + '.resolved',
                          'usageDigest': digest(usage), 'resolvedDigest': digest(resolved)}))
    elif cmd == 'verdict':
        d, row, line = argv[1], json.loads(argv[2]), argv[3]
        os.makedirs(d, exist_ok=True)
        base = os.path.join(d, row['name'][-1])
        usage, resolved = row.pop('usageDigest'), row.pop('resolvedDigest')
        with open(base + '.digests.json', 'w') as f:
            json.dump({'olean': 'not read', 'resolved': resolved, 'usage': usage}, f)
        with open(base + '.digests.json', 'rb') as f:
            digests = digest(f.read())
        with open(base + '.verdict', 'w') as f:
            f.write(line + '\n')
        entry_usage = usage
        if len(argv) > 4 and argv[4] == 'other':
            entry_usage = digest(b'the .usage of another compile')
        spec = {'closure': 'not read', 'digests': base + '.digests.json', 'entry': [
                    ['digests', digests], ['resolved', resolved], ['usage', entry_usage]],
                'header': [], 'identity_file': 'not read', 'module': '.'.join(row['name']), 'pins': 'not read',
                'precompile': False, 'resolved': row['resolved'], 'toolchain': 'not read', 'usage': row['usage']}
        with open(base + '.spec.json', 'w') as f:
            json.dump(spec, f)
        row['digests'] = base + '.digests.json'
        row['verdict'] = {'result': base + '.verdict', 'spec': base + '.spec.json'}
        print(json.dumps(row))
    elif cmd == 'expect':
        expect(argv[1:])
    elif cmd == 'vexpect':
        vexpect(argv[1:])
    elif cmd == 'vrecord':
        vrecord(argv[1], argv[2], argv[3], argv[4])
    elif cmd == 'vapplied':
        vapplied(argv[1])
    elif cmd == 'dup':
        d = json.load(open(argv[1]))
        row = next(r for r in d['modules'] if dotted(r['name']) == argv[2])
        d['modules'].append(dict(row, remove=[comps(argv[3])], replace=None))
        write(argv[1], d)
    elif cmd == 'errors':
        out = json.load(open(argv[1]))
        assert out['errors'], 'no error rows'
        if argv[2] == '-':
            hits = [e for e in out['errors'] if e['module'] is None and argv[3] in e['reason']]
        else:
            hits = [e for e in out['errors'] if e['module'] is not None and dotted(e['module']) == argv[2]
                    and argv[3] in e['reason']]
        assert hits, f'no error of {argv[2]} with {argv[3]!r}: {out["errors"]}'
        print(f'ok error {argv[2]}: {hits[0]["reason"]}')
    elif cmd in ('set', 'foreign', 'index'):
        d = json.load(open(argv[1]))
        row = next(m for m in d['modules'] if m['name'] == comps(argv[2]))
        if cmd == 'set':
            *path, last = argv[3].split('.')
            target = row
            for p in path:
                target = target[p]
            target[last] = json.loads(argv[4])
        elif cmd == 'foreign':
            d['modules'].append(dict(json.loads(json.dumps(row)), name=comps(argv[3])))
        else:
            which = argv[3]
            if which in ('pair1', 'pair3'):
                row['scopes'] = [[0]] if which == 'pair1' else [[0, 0, 0]]
            else:
                row['classes'] = [{'first': 0, 'last': len(d['names']) - 1, 'size': len(d['names']), 'neg': -1,
                                   'frac': 0.5}[which]]
        json.dump(d, open(argv[1], 'w'))
    elif cmd == 'addheader':
        d = json.load(open(argv[1]))
        name = comps(argv[3])
        if name not in d['names']:
            d['names'].append(name)
        row = next(m for m in d['modules'] if m['name'] == comps(argv[2]))
        row['headers'].append(d['names'].index(name))
        json.dump(d, open(argv[1], 'w'))
    elif cmd == 'settop':
        d = json.load(open(argv[1]))
        d[argv[2]] = json.loads(argv[3])
        json.dump(d, open(argv[1], 'w'))
    else:
        raise SystemExit(f'unknown command {cmd}')


if __name__ == '__main__':
    main(sys.argv[1:])
