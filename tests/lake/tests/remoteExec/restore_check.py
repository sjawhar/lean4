#!/usr/bin/env python3
# Copyright (c) 2026 Theorem Labs. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""restore_check.py: checks for the tests of a service-mode restore from the shared Lake cache (remoteExecRestore*).

  restore_check.py untouched LOG TREE MODULE...      no `run` whose target is MODULE, and no `materialize`
                                                     that writes a file of MODULE in TREE
  restore_check.py no-native LOG                     no `run` of a native action, and no `materialize` that
                                                     writes a native artifact
  restore_check.py by-path LOG TARGET TREE REF MODULE
                                                     the one `run` of TARGET takes each file of MODULE that it
                                                     takes at all physically, under the input-root name of that
                                                     file of MODULE, carrying the bytes that the file has in TREE
                                                     and in REF; it takes MODULE's `.olean` (for a native action,
                                                     MODULE's `.c`)
  restore_check.py outputs TREE MODULE...            each compile output of each MODULE in TREE with its SHA-256
  restore_check.py messages OUT                      the severity and text of each Lean message in a build's
                                                     output, without its position
  restore_check.py corrupt MAPPING FIELD             corrupts the shared cache's mapping file MAPPING in FIELD
                                                     (srcHash, target, inputHash or sha256)
  restore_check.py mark TRACE                        the trace has the shared-cache mark and no service record
  restore_check.py unmarked TRACE                    the trace has neither mark and no service record
  restore_check.py no-mark TREE...                   each TREE's build directory holds a trace, and none of its
                                                     traces has the shared-cache mark
  restore_check.py archived-mark ARCHIVE MEMBER      the gzipped tar ARCHIVE holds the trace MEMBER (a path in the
                                                     build directory) with the shared-cache mark
  restore_check.py add-archive-mark TRACE            adds the archive mark to the trace TRACE, which has the
                                                     shared-cache mark, so that it has both
  restore_check.py retire TRACE CACHE                rejects the service record of the trace TRACE, which the Lake
                                                     cache CACHE's mapping of the trace's input also holds, as
                                                     `Module.retireRecord` does: writes the rejection's marker
                                                     beside TRACE and removes TRACE
  restore_check.py shared-reads LOG INPUT COUNT      exactly COUNT GETs of INPUT's mapping, or at most one when
                                                     COUNT is at-most-one
  restore_check.py natives TREE                      each native artifact in TREE (a `.c.o.export`, `.c.o.noexport`
                                                     or shared library under the build directory): its path in the
                                                     build directory, its permission bits and its SHA-256
  restore_check.py native-by-path LOG TARGET TREE REF REL...
                                                     the one `run` of TARGET takes each native artifact that it
                                                     takes at all physically, under an input-root name of the
                                                     artifact of TREE's build directory with that file name,
                                                     carrying the bytes and the executable bit that the artifact
                                                     has in TREE and at the same path in REF's; it takes each REL
                                                     (a path in the build directory)
  restore_check.py native-by-digest LOG TARGET TREE REL...
                                                     the one `run` of TARGET takes each REL by the digest of the
                                                     file of TREE, the service's output that the tree holds
  restore_check.py differ TREE REF [REL...]          each native artifact of REF (or each REL, a path in the
                                                     build directory) is in TREE with other bytes
  restore_check.py same TREE REF REL...              each REL is in TREE with the bytes of REF's
  restore_check.py keys TREE CACHE OUT               each native artifact of TREE: its key in TREE's trace, and
                                                     the keys under which the Lake cache CACHE and the outputs
                                                     file OUT of `lake build -o` name its outputs
  restore_check.py recorded [--seed SEED] TREE REF CACHE OUT [REL...]
                                                     each REL (by default, each native artifact of REF) has a
                                                     service record and one key, not its key in REF (the plain
                                                     route's): TREE's trace, the Lake cache CACHE and the outputs
                                                     file OUT of `lake build -o` name its outputs under that key
                                                     alone, and none of them names REF's key, but CACHE may hold
                                                     the mapping file SEED, unchanged, under REF's key
  restore_check.py seed MAPPING FILE CACHE KEY       puts the Lake cache's mapping file MAPPING, which has a
                                                     service record and names an artifact with the bytes of
                                                     FILE, into the Lake cache CACHE under KEY, in MAPPING's
                                                     package scope, with that artifact
  restore_check.py old-trace TRACE PLAIN DEST        writes the trace TRACE, which has a service record, to
                                                     DEST with the key of the trace PLAIN, as a Lake without
                                                     the service marker wrote it
  restore_check.py mapped DIR                        the target of each mapping of the shared cache in DIR
  restore_check.py drop DIR PATTERN                  removes each mapping in DIR whose target the regular
                                                     expression PATTERN finds, and prints its target
"""
import hashlib, json, os, re, shutil, sys, tarfile
from pathlib import Path

BUILD = Path('.lake/build')
# The outputs of a module's compile, by extension, and their directories under the build directory
OUTPUTS = {ext: 'lib/lean' for ext in ('olean', 'olean.server', 'olean.private', 'ilean', 'ir.sig', 'ir')}
OUTPUTS.update({'c': 'ir', 'bc': 'ir'})
NATIVE_SUFFIXES = ('.c.o.export', '.c.o.noexport', '.so', '.dylib', '.dll')
MESSAGE = re.compile(r'^(info|warning|error): .*?:\d+:\d+: (.*)$')


def requests(log):
    return [row for row in map(json.loads, Path(log).read_text().splitlines()) if 'method' in row]


# The fields of an action's key beside its inputs (`fake_lean_remote.py action_key`), each of them a field of the
# request that Lake sent
KEY_FIELDS = ('argv', 'env', 'outputs', 'platform', 'timeoutSecs', 'workingDirectory')


def action_lines(log):
    """Each action that the fake keyed, from `<LOG>.actions`: the fields of its key, with each input as
    `[rel, <sha-256>/<size>, executable]`."""
    path = Path(f'{log}.actions')
    assert path.is_file(), f'{path}: the fake keyed no action of {log}'
    return [json.loads(line) for line in path.read_text().splitlines() if line.strip()]


def staged_inputs(log, run):
    """The bytes and the executable bit of each input of the request `run`, by the input's path in the action's input
    root: what the staging gave the service. `Reclient.runStaged` copies every input that goes by path into a
    temporary input root and removes that root when the action returns (`Lake/Util/Reclient.lean`), so the `path` of
    such an input names no file when a check runs; the fake hashed each staged file while it existed."""
    rels = sorted(i['rel'] for i in run['inputs'])
    found = {json.dumps(a, sort_keys=True): a for a in action_lines(log)
             if all(a.get(f) == run.get(f) for f in KEY_FIELDS) and sorted(i[0] for i in a['inputs']) == rels}
    assert len(found) == 1, f'{run.get("target")}: {len(found)} actions of {log}.actions have its request\'s inputs'
    return {rel: (digest, executable) for rel, digest, executable in next(iter(found.values()))['inputs']}


def input_root_scope(rel, root, rest, what):
    """The package scope of the input-root name `rel`: Lake names a file of a package's build `<root>/<scope>/<rest>`,
    with one component for the package (contract C2.1, `Build/RemoteExec.lean`)."""
    m = re.fullmatch(rf'{root}/([^/]+)/{re.escape(rest)}', rel)
    assert m, f'{what}: {rel} is not {root}/<package>/{rest}'
    return m[1]


def shared_reads(log, input_hash, expected):
    paths = re.findall(r'^GET (\S+) -> ', Path(log).read_text(), re.MULTILINE)
    count = sum(path.endswith(f'/in/{input_hash}.json') for path in paths)
    if expected == 'at-most-one':
        assert count <= 1, f'{input_hash}: {count} shared mapping GETs, expected at most one'
    else:
        assert count == int(expected), f'{input_hash}: {count} shared mapping GETs, expected {expected}'
    print(f'{input_hash}: {count} shared mapping GETs')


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


def no_native(log):
    for row in requests(log):
        params = row['params']
        if row['method'] == 'run':
            # A Lean module's target is its name; a native action's names its facet after `:`
            assert ':' not in params['target'], f'the service got a run request for {params["target"]}'
        elif row['method'] == 'materialize':
            written = [f['path'] for f in params['files'] if f['path'].endswith(NATIVE_SUFFIXES)]
            assert not written, f'materialized {written}'


def by_path(log, target, tree, ref, module):
    # The request's `path` is a copy in a temporary input root that `Reclient.runStaged` removes when the action
    # returns, so no check can read it or compare it with a file of TREE. What is left of "takes the file of MODULE in
    # TREE by path", and what this checks: the file goes physically and not by digest, under the input-root name that
    # Lake gives MODULE's file of that extension, carrying the bytes that MODULE's file in TREE holds, which are REF's.
    run = one_run(log, target)
    staged = staged_inputs(log, run)
    suffixes = {f'/{module_path(module)}.{ext}': ext for ext in OUTPUTS}
    taken, scopes = {}, set()
    for item in run['inputs']:
        ext = next((e for s, e in suffixes.items() if item['rel'].endswith(s)), None)
        if ext is None:
            continue
        assert 'digest' not in item and 'path' in item, f'{target}: {item["rel"]} is not by path: {item}'
        root = 'ir' if OUTPUTS[ext] == 'ir' else 'lib'
        scopes.add(input_root_scope(item['rel'], root, f'{module_path(module)}.{ext}', target))
        local, expected = module_files(tree, module)[ext], module_files(ref, module)[ext]
        assert local.is_file(), f'{target}: {module}.{ext} is not in {tree}'
        assert file_digest(local) == file_digest(expected), f'{target}: {local} has other bytes than {expected}'
        assert staged[item['rel']][0] == file_digest(local), \
            f'{target}: {item["rel"]} reached the service as {staged[item["rel"]][0]}, not as {local}'
        taken[ext] = item['rel']
    assert len(scopes) <= 1, f'{target}: takes {module} under the scopes {sorted(scopes)}'
    required = 'c' if ':' in target else 'olean'
    assert required in taken, f'{target}: takes no {module}.{required} ({sorted(taken)})'
    for ext in sorted(taken):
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


def unmarked(trace):
    data = json.loads(Path(trace).read_text())
    assert 'fromRemoteCache' not in data, f'{trace}: has the shared-cache mark'
    assert 'fromArchive' not in data, f'{trace}: has the archive mark'
    assert 'remote' not in data, f'{trace}: has a service record'


def no_mark(trees):
    for tree in trees:
        traces = sorted((Path(tree) / BUILD).rglob('*.trace'))
        assert traces, f'{tree}: no trace in {BUILD}'
        marked = [str(t) for t in traces if 'fromRemoteCache' in json.loads(t.read_text())]
        assert not marked, f'{tree}: the shared-cache mark in {", ".join(marked)}'
        print(f'{tree}: {len(traces)} traces, none with the shared-cache mark')


def archived_mark(archive, member):
    with tarfile.open(archive) as tar:
        found, = [m for m in tar.getmembers() if os.path.normpath(m.name) == os.path.normpath(member)]
        data = json.load(tar.extractfile(found))
    assert data.get('fromRemoteCache') is True, f'{archive}: {member} has no shared-cache mark'
    print(f'{archive}: {member} has the shared-cache mark')


def add_archive_mark(trace):
    path = Path(trace)
    data = json.loads(path.read_text())
    assert data.get('fromRemoteCache') is True and 'fromArchive' not in data, \
        f'{trace}: not a trace with the shared-cache mark alone'
    path.write_text(json.dumps(dict(data, fromArchive=True)))
    print(f'{trace}: has both marks')


def retire(trace, cache):
    data = json.loads(Path(trace).read_text())
    record = data['remote']
    mapping, = (Path(cache) / 'outputs').rglob(f'{data["depHash"]}.json')
    assert json.loads(mapping.read_text()).get('remote') == record, f'{mapping}: holds another record than {trace}'
    # `Module.rejectedRecordFile`: the SHA-256 of the record's JSON, compact with sorted keys as Lean writes it
    key = hashlib.sha256(json.dumps(record, separators=(',', ':'), sort_keys=True).encode()).hexdigest()
    marker = Path(f'{trace}.remote-rejected-{key}')
    marker.touch()
    Path(trace).unlink()
    print(marker, 'rejects the record of', mapping)


def file_digest(path):
    return f'{sha256(path)}/{Path(path).stat().st_size}'


def mode(path):
    return Path(path).stat().st_mode & 0o7777


def native_files(tree):
    build = Path(tree) / BUILD
    return {str(p.relative_to(build)): p for p in sorted(build.rglob('*'))
            if p.is_file() and p.name.endswith(NATIVE_SUFFIXES)}


def natives(tree):
    for rel, path in native_files(tree).items():
        print(rel, oct(mode(path)), sha256(path))


def one_run(log, target):
    runs = [r['params'] for r in requests(log) if r['method'] == 'run' and r['params'].get('target') == target]
    assert len(runs) == 1, f'{target}: {len(runs)} run requests'
    return runs[0]


def native_inputs(run):
    return [item for item in run['inputs'] if item['rel'].endswith(NATIVE_SUFFIXES)]


def native_input_names(scope, rel):
    """The names that Lake can give the build file REL, a path in the build directory, in the action's input root: its
    path below the package's `leanLibDir` or `buildDir` (`remoteBuildPath`), and the name of a module's plugin or of a
    library (`remoteModulePluginPath`, `remoteLibraryPath`), which a module's request takes."""
    names = {f'native/{scope}/{rel}', f'native/{scope}/module/{Path(rel).name}',
             f'native/{scope}/library/{Path(rel).name}'}
    for root, d in (('lib', 'lib/lean'), ('ir', 'ir')):
        if rel.startswith(f'{d}/'):
            names.add(f'{root}/{scope}/{rel[len(d) + 1:]}')
    return names


def native_by_path(log, target, tree, ref, rels):
    # The request's `path` is a copy in a temporary input root that `Reclient.runStaged` removes when the action
    # returns, so it is no file of TREE's build directory here and its name no longer gives the artifact's path there.
    # The artifact is the one of TREE whose name the input root's name holds, and this checks what is left of "takes
    # that artifact of TREE by path": it goes physically and not by digest, under a name that Lake gives it in the
    # input root, carrying the bytes and the executable bit that it has in TREE, which are REF's. The rest of the
    # permission bits is no longer a claim about this artifact: the staging writes its copy with `Reclient.writeMode`,
    # which gives every copy the same bits beside the executable one.
    run = one_run(log, target)
    staged = staged_inputs(log, run)
    local_files = native_files(tree)
    taken = set()
    for item in native_inputs(run):
        assert 'digest' not in item and 'path' in item, f'{target}: {item["rel"]} is not by path: {item}'
        parts = item['rel'].split('/')
        assert len(parts) > 2 and parts[0] in ('lib', 'ir', 'native'), \
            f'{target}: {item["rel"]} is no name of the input root'
        scope, name = parts[1], parts[-1]
        # A library's initializer comes from its file name, which the action sees in the input's `rel`
        found = [rel for rel in local_files if Path(rel).name == name]
        assert len(found) == 1, f'{target}: {name} is {found or "no artifact"} in {tree}'
        rel, = found
        assert item['rel'] in native_input_names(scope, rel), \
            f'{target}: takes {rel} as {item["rel"]}, not as one of {sorted(native_input_names(scope, rel))}'
        local, expected = local_files[rel], Path(ref) / BUILD / rel
        assert expected.is_file(), f'{target}: {rel} is not at that path in {ref}'
        assert file_digest(local) == file_digest(expected), f'{target}: {local} has other bytes than {expected}'
        digest, executable = staged[item['rel']]
        assert digest == file_digest(local), \
            f'{target}: {item["rel"]} reached the service as {digest}, not as {local}'
        assert executable == bool(mode(local) & 0o111) == bool(mode(expected) & 0o111), \
            f'{target}: {item["rel"]} reached the service {"" if executable else "not "}executable, and {local} is ' \
            f'{oct(mode(local))}, {expected} {oct(mode(expected))}'
        taken.add(rel)
    missing = set(rels) - taken
    assert not missing, f'{target}: takes no {sorted(missing)} by path ({sorted(taken)})'
    for rel in sorted(taken):
        print(f'{target} takes {rel} by path')


def native_by_digest(log, target, tree, rels):
    by_name = {Path(item['rel']).name: item for item in native_inputs(one_run(log, target))}
    for rel in rels:
        local = Path(tree) / BUILD / rel
        item = by_name.get(local.name)
        assert item is not None, f'{target}: takes no {rel}'
        assert 'path' not in item and item.get('digest') == file_digest(local), \
            f'{target}: takes {rel} as {item}, not by the digest of {local}'
        print(f'{target} takes {rel} by digest')


def differ(tree, ref, rels):
    expected = {rel: Path(ref) / BUILD / rel for rel in rels} if rels else native_files(ref)
    for rel, path in expected.items():
        local = Path(tree) / BUILD / rel
        assert local.is_file(), f'{rel}: not in {tree}'
        assert path.is_file(), f'{rel}: not in {ref}'
        assert sha256(local) != sha256(path), f'{rel}: {local} has the bytes of {path}'
        print(rel, 'has other bytes than', path)


def same(tree, ref, rels):
    for rel in rels:
        local, expected = Path(tree) / BUILD / rel, Path(ref) / BUILD / rel
        assert sha256(local) == sha256(expected), f'{rel}: {local} has other bytes than {expected}'
        print(rel, 'has the bytes of', expected)


def trace_of(tree, rel):
    return json.loads((Path(tree) / BUILD / f'{rel}.trace').read_text())


def cache_mappings(cache):
    for path in (Path(cache) / 'outputs').rglob('*.json'):
        data = json.loads(path.read_text())
        # A mapping of the old format is its outputs alone
        yield path.stem, data['data'] if isinstance(data, dict) and 'schemaVersion' in data else data


def output_entries(out):
    # The first line is the file's schema version, each other one `[inputHash, outputs]`
    return [(str(key), data) for key, data in map(json.loads, filter(None, Path(out).read_text().splitlines()[1:]))]


def recorded(tree, ref, cache, out, rels, seed_mapping=None):
    cached, written = list(cache_mappings(cache)), output_entries(out)
    for rel in rels or native_files(ref):
        trace = trace_of(tree, rel)
        key, plain, outputs = str(trace['depHash']), str(trace_of(ref, rel)['depHash']), trace['outputs']
        assert 'remote' in trace, f'{rel}: its trace has no service record'
        assert key != plain, f"{rel}: its trace has the plain route's key {plain}"
        in_cache = {k for k, data in cached if data == outputs}
        in_out = {k for k, data in written if data == outputs}
        assert in_cache == {key}, f'{rel}: the Lake cache maps its outputs under {sorted(in_cache)}, not {key} alone'
        assert in_out == {key}, f'{rel}: the outputs file has its outputs under {sorted(in_out)}, not {key} alone'
        for path in (Path(cache) / 'outputs').rglob(f'{plain}.json'):
            assert seed_mapping is not None, f'{rel}: the Lake cache maps {plain}'
            assert path.read_bytes() == Path(seed_mapping).read_bytes(), \
                f'{rel}: the Lake cache maps {plain} in {path}, which is not the seed {seed_mapping}'
        assert plain not in {k for k, _ in written}, f'{rel}: the outputs file has {plain}'
        print(rel, 'is recorded under', key, 'alone')


def seed(mapping, file, cache, key):
    src = Path(mapping)
    entry = json.loads(src.read_text())
    assert isinstance(entry, dict) and 'schemaVersion' in entry, f'{mapping}: not a mapping with a header'
    assert 'remote' in entry, f'{mapping}: no service record'
    rel = entry['data']
    assert isinstance(rel, str), f'{mapping}: names no single artifact: {rel}'
    # A Lake cache mapping is `<cache>/outputs/<scope>/<key>.json`, and its artifact `<cache>/artifacts/<data>`
    art = src.parents[2] / 'artifacts' / rel
    assert sha256(art) == sha256(file), f'{mapping}: its artifact {art} has other bytes than {file}'
    dest = Path(cache) / 'outputs' / src.parent.name / f'{key}.json'
    assert not dest.exists(), f'{dest}: exists'
    dest.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(src, dest)
    (Path(cache) / 'artifacts').mkdir(parents=True, exist_ok=True)
    shutil.copy2(art, Path(cache) / 'artifacts' / rel)
    print(dest, 'is', src, 'with the artifact', rel)


def old_trace(trace, plain, dest):
    data = json.loads(Path(trace).read_text())
    assert 'remote' in data, f'{trace}: no service record'
    assert 'fromRemoteCache' not in data, f'{trace}: has the shared-cache mark'
    data['depHash'] = json.loads(Path(plain).read_text())['depHash']
    Path(dest).write_text(json.dumps(data))
    print(dest, 'is', trace, 'under the key', data['depHash'])


def keys(tree, cache, out):
    cached, written = list(cache_mappings(cache)), output_entries(out)
    for rel in native_files(tree):
        trace = trace_of(tree, rel)
        outputs = trace['outputs']
        print(rel, trace['depHash'], sorted(k for k, data in cached if data == outputs),
              sorted(k for k, data in written if data == outputs))


def mappings(d):
    return [(path, json.loads(path.read_text())['target']) for path in sorted(Path(d).glob('*.json'))]


def mapped(d):
    for _, target in mappings(d):
        print(target)


def drop(d, pattern):
    for path, target in mappings(d):
        if re.search(pattern, target):
            path.unlink()
            print(target)


def main():
    command, *args = sys.argv[1:]
    if command == 'untouched':
        log, tree, *modules = args
        untouched(log, tree, modules)
    elif command == 'no-native':
        no_native(*args)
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
    elif command == 'unmarked':
        unmarked(*args)
    elif command == 'no-mark':
        no_mark(args)
    elif command == 'archived-mark':
        archived_mark(*args)
    elif command == 'add-archive-mark':
        add_archive_mark(*args)
    elif command == 'retire':
        retire(*args)
    elif command == 'shared-reads':
        shared_reads(*args)
    elif command == 'natives':
        natives(*args)
    elif command == 'native-by-path':
        log, target, tree, ref, *rels = args
        native_by_path(log, target, tree, ref, rels)
    elif command == 'native-by-digest':
        log, target, tree, *rels = args
        native_by_digest(log, target, tree, rels)
    elif command == 'differ':
        tree, ref, *rels = args
        differ(tree, ref, rels)
    elif command == 'same':
        tree, ref, *rels = args
        same(tree, ref, rels)
    elif command == 'keys':
        keys(*args)
    elif command == 'recorded':
        seed_mapping = None
        if args[:1] == ['--seed']:
            seed_mapping, *args = args[1:]
        tree, ref, cache, out, *rels = args
        recorded(tree, ref, cache, out, rels, seed_mapping)
    elif command == 'seed':
        seed(*args)
    elif command == 'old-trace':
        old_trace(*args)
    elif command == 'mapped':
        mapped(*args)
    elif command == 'drop':
        drop(*args)
    else:
        raise ValueError(command)


if __name__ == '__main__':
    main()
