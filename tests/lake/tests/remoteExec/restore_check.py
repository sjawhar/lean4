#!/usr/bin/env python3
# Copyright (c) 2026 Theorem Labs. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""restore_check.py: checks for the tests of a service-mode restore from the shared Lake cache (remoteExecRestore*).

  restore_check.py untouched LOG TREE MODULE...      no `run` whose target is MODULE, and no `materialize`
                                                     that writes a file of MODULE in TREE
  restore_check.py by-path LOG TARGET TREE REF MODULE
                                                     the one `run` of TARGET takes each file of MODULE that it
                                                     takes at all by path, the file of MODULE in TREE, with the
                                                     bytes of that file in REF; it takes MODULE's `.olean` (for a
                                                     native action, MODULE's `.c`)
  restore_check.py outputs TREE MODULE...            each compile output of each MODULE in TREE with its SHA-256
  restore_check.py messages OUT                      the severity and text of each Lean message in a build's
                                                     output, without its position
  restore_check.py corrupt MAPPING FIELD             corrupts the shared cache's mapping file MAPPING in FIELD
                                                     (srcHash, target, inputHash or sha256)
  restore_check.py mark TRACE                        the trace has the shared-cache mark and no service record
"""
import hashlib, json, re, shutil, sys
from pathlib import Path

BUILD = Path('.lake/build')
# The outputs of a module's compile, by extension, and their directories under the build directory
OUTPUTS = {ext: 'lib/lean' for ext in ('olean', 'olean.server', 'olean.private', 'ilean', 'ir.sig', 'ir')}
OUTPUTS.update({'c': 'ir', 'bc': 'ir'})
MESSAGE = re.compile(r'^(info|warning|error): .*?:\d+:\d+: (.*)$')


def requests(log):
    return [row for row in map(json.loads, Path(log).read_text().splitlines()) if 'method' in row]


def module_path(module):
    return module.replace('.', '/')


def module_files(tree, module):
    return {ext: Path(tree) / BUILD / d / f'{module_path(module)}.{ext}' for ext, d in OUTPUTS.items()}


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def untouched(log, tree, modules):
    rows = requests(log)
    for module in modules:
        runs = [r for r in rows if r['method'] == 'run' and r['params'].get('target') == module]
        assert not runs, f'{module}: the service got a run request for it'
        files = {str(p.resolve()) for p in module_files(tree, module).values()}
        written = [f['path'] for r in rows if r['method'] == 'materialize' for f in r['params']['files']
                   if str(Path(f['path']).resolve()) in files]
        assert not written, f'{module}: materialized {written}'


def by_path(log, target, tree, ref, module):
    runs = [r['params'] for r in requests(log) if r['method'] == 'run' and r['params'].get('target') == target]
    assert len(runs) == 1, f'{target}: {len(runs)} run requests'
    suffixes = {f'/{module_path(module)}.{ext}': ext for ext in OUTPUTS}
    taken = {}
    for item in runs[0]['inputs']:
        ext = next((e for s, e in suffixes.items() if item['rel'].endswith(s)), None)
        if ext is None:
            continue
        assert 'digest' not in item and 'path' in item, f'{target}: {item["rel"]} is not by path: {item}'
        local = module_files(tree, module)[ext]
        assert Path(item['path']).resolve() == local.resolve(), f'{target}: {item["path"]} is not {local}'
        expected = module_files(ref, module)[ext]
        assert sha256(item['path']) == sha256(expected), f'{target}: {item["path"]} has other bytes than {expected}'
        taken[ext] = item['path']
    required = 'c' if ':' in target else 'olean'
    assert required in taken, f'{target}: takes no {module}.{required} ({sorted(taken)})'
    for ext, path in sorted(taken.items()):
        print(f'{target} takes {module}.{ext} by path')


def outputs(tree, modules):
    for module in modules:
        for ext, path in module_files(tree, module).items():
            if path.exists():
                print(module, ext, sha256(path))


def messages(out):
    for line in Path(out).read_text().splitlines():
        m = MESSAGE.match(line.strip())
        if m:
            print(m[1], m[2])


def corrupt(mapping, field):
    path = Path(mapping)
    data = json.loads(path.read_text())
    if field == 'srcHash':
        data['srcHash'] = '0000000000000000'
    elif field == 'target':
        data['target'] = 'T.C'
    elif field == 'inputHash':
        data['inputHash'] = '0000000000000000'
    elif field == 'sha256':
        # Each artifact goes where its mapping now names it, so the download succeeds and its check fails
        bad = '0' * 64
        artifacts = path.parent.parent / 'a'
        for good in data['sha256'].values():
            shutil.copyfile(artifacts / f'{good}.art', artifacts / f'{bad}.art')
        data['sha256'] = {name: bad for name in data['sha256']}
    else:
        raise ValueError(field)
    path.write_text(json.dumps(data, separators=(',', ':')))


def mark(trace):
    data = json.loads(Path(trace).read_text())
    assert data.get('fromRemoteCache') is True, f'{trace}: no shared-cache mark'
    assert 'remote' not in data, f'{trace}: has a service record'
    assert 'fromArchive' not in data, f'{trace}: has the archive mark'


def main():
    command, *args = sys.argv[1:]
    if command == 'untouched':
        log, tree, *modules = args
        untouched(log, tree, modules)
    elif command == 'by-path':
        by_path(*args)
    elif command == 'outputs':
        tree, *modules = args
        outputs(tree, modules)
    elif command == 'messages':
        messages(*args)
    elif command == 'corrupt':
        corrupt(*args)
    elif command == 'mark':
        mark(*args)
    else:
        raise ValueError(command)


if __name__ == '__main__':
    main()
