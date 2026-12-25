# Copyright (c) 2026 Theorem Labs. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Check the requests, traces, mappings and usage store entries of the question-record fixtures."""

from collections import Counter
import hashlib
import json
import os
from pathlib import Path
import sys


PACKAGE = 'cutoff'
REMOTE_LIB = f'lib/{PACKAGE}.0/'
# The question records every module compile writes (`lean --qtrace --qcontrib --qtimes`, C2)
RECORDS = ('qtrace', 'qcontrib', 'qtimes')


def read_json(path):
    return json.loads(path.read_text())


def module_path(target):
    return target.replace('.', '/')


def stem(tree, target):
    return tree / '.lake/build/lib/lean' / module_path(target)


def digest(data):
    return f'{hashlib.sha256(data).hexdigest()}/{len(data)}'


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def runs(log):
    return [row['params'] for row in map(json.loads, log.read_text().splitlines())
            if row.get('method') == 'run' and row['params']['mnemonic'] == 'LeanModule']


def actions(log):
    return [(hashlib.sha256(line).hexdigest(), json.loads(line))
            for line in Path(f'{log}.actions').read_bytes().splitlines()]


def module_action(rows, target):
    rel = REMOTE_LIB + module_path(target) + '.olean'
    action, = [(key, row) for key, row in rows if rel in row['outputs']]
    return action


def store_entries(cache):
    """Every entry of the usage store under CACHE (`usage/v1`, C4) by module: the entries each `idx/<identity>` lists."""
    store = cache / 'usage' / 'v1'
    idx = store / 'idx'
    found = {}
    if not idx.is_dir():
        return found
    for listing in sorted(idx.iterdir()):
        if '.tmp.' in listing.name:
            continue
        for name in read_json(listing):
            entry = read_json(store / 'cas' / name)
            assert entry['identity'] == listing.name, (listing, name, entry)
            found.setdefault(entry['module'], []).append(entry)
    return found


def check_requests(log, tree, inventory):
    requests = runs(log)
    assert Counter(req['target'] for req in requests) == Counter(inventory.keys()), (log, requests, inventory)
    entries = actions(log)
    for req in requests:
        target = req['target']
        kind = inventory[target]
        rel = module_path(target)
        # The source under both of its names (`remoteClientSrcPath`): the client's first, then its path in the
        # package, which `lean` reads; both by path, never inline
        source, pkg_source = f'src/{rel}.lean', f'{rel}.lean'
        out = REMOTE_LIB + rel
        argv, outputs = req['argv'], req['outputs']
        # The question records at the module's paths in the library, bound to the compile's identity (C2), declared
        # outputs
        flags = [f'--{ext}={out}.{ext}' for ext in RECORDS]
        assert all(f in argv for f in flags), (target, 'missing --qtrace, --qcontrib or --qtimes', argv)
        at = argv.index(flags[0])
        identity = argv[at + 3] if at + 3 < len(argv) else ''
        assert argv[at:at + 3] == flags and identity.startswith('--qtrace-identity=') and \
            len(identity.split('=', 1)[1]) == 64, (target, 'the record flags are not together with the identity', argv)
        assert all(f'{out}.{ext}' in outputs for ext in RECORDS), (target, outputs)
        assert not [file for file in req['files'] if file['rel'] in (source, pkg_source)], (target, req['files'])
        inputs = [item for item in req['inputs'] if item['rel'] in (source, pkg_source)]
        assert [item['rel'] for item in inputs] == [source, pkg_source], (target, inputs)
        assert req['inputs'][:2] == inputs, (target, req['inputs'][:2])
        for item in inputs:
            assert os.path.samefile(item['path'], tree / f'{rel}.lean'), item

        source_bytes = (tree / f'{rel}.lean').read_bytes()
        _, action = module_action(entries, target)
        assert action['argv'] == argv and action['outputs'] == outputs, (target, action, req)
        src_inputs = [[path, content, executable] for path, content, executable in action['inputs']
                      if path == source]
        assert src_inputs == [[source, digest(source_bytes), False]], (target, src_inputs)
        assert (out + '.olean.private' in outputs) == (kind in ('module', 'postponed')), (target, outputs)
        assert ('-c' in argv) == (kind != 'postponed'), (target, argv)
        workspace_imports = [path for path, _, _ in action['inputs'] if path.startswith(REMOTE_LIB)]
        if kind in ('leaf', 'failed'):
            assert not workspace_imports, (target, workspace_imports)
        if kind == 'plain':
            assert workspace_imports, (target, action)


def service_record(actions, cas, target, base, parts):
    key, action = module_action(actions, target)
    result = read_json(cas / 'ac' / key)
    assert result['exitCode'] == 0 and result['action'] == key + '/0', (target, result)
    actual = {}
    for output in result['outputs']:
        rel = output['rel']
        assert rel in action['outputs'], (target, rel)
        # The compile's read record, at a fixed name in the input root (`serviceReadsName`): the service record names it
        # `reads` (`Module.remoteOutputFiles`)
        if rel == 'reads.json':
            actual['reads'] = {'digest': output['digest'], 'executable': output['executable']}
            continue
        # Separate the module path from the extension, which may itself contain a dot.
        prefix, ext = rel.split('/' + module_path(target) + '.', 1)
        assert prefix in (REMOTE_LIB.rstrip('/'), f'ir/{PACKAGE}.0'), (target, output)
        actual[ext] = {'digest': output['digest'], 'executable': output['executable']}
    for ext, data in {'olean': base.with_suffix('.olean').read_bytes(),
                      'qtrace': (parts / f'{target}.qtrace').read_bytes(),
                      'qcontrib': (parts / f'{target}.qcontrib').read_bytes()}.items():
        assert actual[ext] == {'digest': digest(data), 'executable': False}, (target, ext, actual[ext])
    return {'action': result['action'], 'outputs': actual}


def check_records(tree, cache, parts, log, cas, mode, inventory):
    """MODE `no-cache`: the build kept no artifact-cache mapping; `store`: it kept one per module, and the usage store
    holds exactly one entry of each module; `promotion`: as `store`, but earlier compiles may have left entries too. In
    every mode each module's entry binds the tree's `.qtrace`, `.qcontrib` and `.olean` (C4)."""
    entries = actions(log) if log is not None else None
    mapping_dir = cache / 'outputs' / PACKAGE
    stored = store_entries(cache)
    expected_stored = set()
    for target, kind in inventory.items():
        base = stem(tree, target)
        trace = read_json(base.with_suffix('.trace'))
        assert trace['depHash'], (target, trace)
        # A local compile saves its local hash; a service compile's trace has the service record in its place
        # (`buildAction`, Build/Common.lean)
        assert entries is not None or trace.get('localHash'), (target, trace)
        expected = service_record(entries, cas, target, base, parts) if entries is not None else None
        assert trace.get('remote') == expected, (target, trace, expected)

        # A precompiled module is never kept (`ineligible`), whether or not its compile left an entry
        if kind != 'precompiled':
            expected_stored.add(target)
            own = [e for e in stored.get(target, [])
                   if e['trace'] == sha256(base.with_suffix('.qtrace').read_bytes())
                   and e['contrib'] == sha256(base.with_suffix('.qcontrib').read_bytes())]
            assert own, (target, 'no store entry binds its records', stored.get(target))
            assert all(e['outputs']['olean'] == sha256(base.with_suffix('.olean').read_bytes()) for e in own), \
                (target, own)
            if mode in ('no-cache', 'store'):
                assert len(stored[target]) == 1, (target, stored[target])

        mapping = mapping_dir / f"{trace['depHash']}.json"
        if mode == 'no-cache':
            assert not mapping.exists(), mapping
            continue
        entry = read_json(mapping)
        data = entry['data']
        assert entry.get('remote') == expected, (target, entry, expected)
        assert {k: v for k, v in trace['outputs'].items() if k != 'l'} == {
            k: v for k, v in data.items() if k != 'l'
        }, (target, trace, entry)

    actual = {m for m in stored if inventory.get(m) != 'precompiled'}
    assert actual == expected_stored, (tree, actual, expected_stored)
    if mode == 'no-cache':
        assert not list(mapping_dir.glob('*.json')), mapping_dir


def compare_records(tree, parts, reference, reference_parts, modules):
    for target in modules:
        pairs = [(stem(tree, target).with_suffix('.olean'), stem(reference, target).with_suffix('.olean'))]
        pairs += [(parts / f'{target}.{ext}', reference_parts / f'{target}.{ext}') for ext in ('qtrace', 'qcontrib')]
        for produced, expected in pairs:
            assert produced.read_bytes() == expected.read_bytes(), (produced, expected)


def promotion_inputs(log, tree, before):
    entries = actions(log)
    for consumer, producer in [('T.I', 'T.A'), ('T.M', 'T.I')]:
        _, action = module_action(entries, consumer)
        rel = REMOTE_LIB + module_path(producer) + '.olean'
        blob = stem(tree, producer).with_suffix('.olean').read_bytes()
        inputs = [item for item in action['inputs'] if item[0] == rel]
        assert inputs == [[rel, digest(blob), False]], (consumer, inputs, producer)
    for target in ('T.A', 'T.I'):
        old = (before / f'{target}.olean').read_bytes()
        assert old != stem(tree, target).with_suffix('.olean').read_bytes(), (target, 'promotion did not change bytes')


def check_wrong_digest(log, target, ext, materialized):
    result, = [row for row in map(json.loads, log.read_text().splitlines()) if row['target'] == target]
    observed = digest(materialized.read_bytes())
    assert result['outputs'][ext] != observed, (target, ext, result['outputs'], observed)


def materialized_files(log):
    return [item for row in map(json.loads, log.read_text().splitlines()) if row.get('method') == 'materialize'
            for item in row['params']['files']]


def record_fetches(log, tree, modules, exts=('qtrace', 'qcontrib')):
    """Print, for each record EXT (default `.qtrace` and `.qcontrib`) of each module, how many files of the fake's
    `materialize` requests in LOG had its digest (from the service record of the module's trace): `eager` those written
    at the record's own path with the module's other outputs, `fetched` those written elsewhere."""
    files = materialized_files(log)
    for target in modules:
        base = stem(tree, target)
        outputs = read_json(base.with_suffix('.trace'))['remote']['outputs']
        for ext in exts:
            d = outputs[ext]['digest']
            own = os.path.realpath(base.parent / f'{base.name}.{ext}')
            hits = [os.path.realpath(item['path']) == own for item in files if item['digest'] == d]
            print(f'{target} {ext} eager={hits.count(True)} fetched={hits.count(False)}')


def main():
    command, *args = sys.argv[1:]
    if command == 'requests':
        log, tree, *modules = args
        check_requests(Path(log), Path(tree), dict(spec.split(':') for spec in modules))
    elif command == 'records':
        tree, cache, parts, log, cas, mode, *modules = args
        assert mode in ('no-cache', 'store', 'promotion'), mode
        check_records(Path(tree), Path(cache), Path(parts), Path(log) if log != '-' else None,
                      Path(cas), mode, dict(spec.split(':') for spec in modules))
    elif command == 'compare':
        tree, parts, reference, reference_parts, *modules = args
        compare_records(Path(tree), Path(parts), Path(reference), Path(reference_parts),
                        [spec.split(':')[0] for spec in modules])
    elif command == 'promotion-inputs':
        promotion_inputs(*map(Path, args))
    elif command == 'wrong-digest':
        log, target, ext, materialized = args
        check_wrong_digest(Path(log), target, ext, Path(materialized))
    elif command == 'fetches':
        exts = ('qtrace', 'qcontrib')
        if args and args[0].startswith('--ext='):
            exts = tuple(args[0][len('--ext='):].split(','))
            args = args[1:]
        log, tree, *modules = args
        record_fetches(Path(log), Path(tree), modules, exts)
    else:
        raise ValueError(command)


if __name__ == '__main__':
    main()
