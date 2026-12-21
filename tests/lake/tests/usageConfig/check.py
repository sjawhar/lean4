#!/usr/bin/env python3
"""check.py: helpers of tests/lake/tests/usageConfig.

  check.py snapshot DIR       every path under DIR, sorted, with its type, size, modification time and SHA-256 (for a
                              file) or link target, so that two snapshots differ when anything was created, removed,
                              written or touched
  check.py record REC.json    checks the fixture's config record: package and library order, values, the owner of
                              each module by the record (the first package with a library making it buildable, the
                              last such library in it), input digests
  check.py parity REC.json MOD SETUP.json
                              the server options of MOD's owner in the record equal the options of Lake's setup
"""
import hashlib
import json
import os
import sys


def snapshot(root):
    rows = []
    for dp, dns, fs in os.walk(root):
        dns.sort()
        for name in sorted(dns + fs):
            p = os.path.join(dp, name)
            st = os.lstat(p)
            rel = os.path.relpath(p, root)
            if os.path.islink(p):
                rows.append(f'{rel}\tlink\t{os.readlink(p)}\t{st.st_mtime_ns}')
            elif os.path.isdir(p):
                rows.append(f'{rel}\tdir\t\t{st.st_mtime_ns}')
            else:
                h = hashlib.sha256(open(p, 'rb').read()).hexdigest()
                rows.append(f'{rel}\tfile\t{st.st_size}\t{st.st_mtime_ns}\t{h}')
    print('\n'.join(rows))


def dotted(n):
    return '.'.join(n)


def matches(glob, mod):
    n = glob['module']
    if glob['kind'] == 'one':
        return n == mod
    prefix = mod[:len(n)] == n
    if glob['kind'] == 'submodules':
        return prefix and n != mod
    return prefix


def buildable(lib, mod):
    globs = lib['globs']
    return any(matches(g, mod) for g in globs) or any(
        mod[:len(r)] == r and any(matches(g, r) for g in globs) for r in lib['roots'])


def owner(rec, mod):
    for pkg in rec['packages']:
        for lib in reversed(pkg['libraries']):
            if buildable(lib, mod):
                return pkg, lib
    return None, None


def record(path):
    rec = json.load(open(path))
    ok = True

    def expect(what, got, want):
        nonlocal ok
        if got != want:
            print(f'FAIL {what}: {got!r}, expected {want!r}')
            ok = False
        else:
            print(f'ok {what}')
    expect('kind and version', (rec['kind'], rec['version']), ('ConfigRecord', 1))
    expect('package order', [dotted(p['name']) for p in rec['packages']], ['test', 'dep'])
    root, dep = rec['packages']
    expect('library order', [dotted(l['name']) for l in root['libraries']], ['A', 'B', 'C'])
    libs = {dotted(l['name']): l for l in root['libraries']}
    expect('dependency directory', dep['dir'], 'dep')
    expect('dependency library source directory', dep['libraries'][0]['srcDir'], 'dep/src')
    expect('precompileModules', [libs[n]['precompileModules'] for n in 'ABC'], [False, False, True])
    expect('options of A', libs['A']['leanOptions'], {'weak.lib': 'A'})
    expect('options of B', libs['B']['leanOptions'], {'weak.lib': 'B'})
    expect('arguments of B', '--tstack=1000' in libs['B']['leanArgs'], True)
    expect('globs of B', libs['B']['globs'], [{'kind': 'one', 'module': ['A', 'Shadow']}])
    p, l = owner(rec, ['A', 'Shadow'])
    expect('owner of A.Shadow', dotted(l['name']), 'B')
    p, l = owner(rec, ['A', 'Foo'])
    expect('owner of A.Foo', dotted(l['name']), 'A')
    p, l = owner(rec, ['D'])
    expect('owner of D', dotted(p['name']), 'dep')
    ws = os.path.dirname(os.path.abspath(path))
    inputs = {i['path']: i['sha256'] for i in rec['inputs']}
    for f in ('lakefile.lean', 'dep/lakefile.toml', 'lake-manifest.json'):
        fp = os.path.join(ws, 'ws', f)
        want = hashlib.sha256(open(fp, 'rb').read()).hexdigest() if os.path.exists(fp) else None
        expect(f'digest of {f}', inputs.get(f), want)
    return 0 if ok else 1


def parity(rec_path, mod, setup_path):
    rec = json.load(open(rec_path))
    _, lib = owner(rec, mod.split('.'))
    setup = json.loads(open(setup_path).read().strip().splitlines()[-1])
    if lib is None:
        print(f'UNKNOWN: no owner of {mod} in the record')
        return 2
    if lib['serverOptions'] != setup['options']:
        print(f'FAIL {mod}: record {lib["serverOptions"]}, Lake setup {setup["options"]}')
        return 1
    print(f'ok {mod}: {dotted(lib["name"])} {setup["options"]}')
    return 0


if __name__ == '__main__':
    cmd = sys.argv[1]
    if cmd == 'snapshot':
        snapshot(sys.argv[2])
    elif cmd == 'record':
        sys.exit(record(sys.argv[2]))
    elif cmd == 'parity':
        sys.exit(parity(*sys.argv[2:5]))
    else:
        sys.exit(f'unknown command {cmd}')
