# Copyright (c) 2026 Theorem Labs. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Assertions over lazy service builds, their requests, on-disk artifacts and Lake traces."""

from collections import Counter
import hashlib
import json
from pathlib import Path
import re
import sys

from usage_records import actions, digest, module_path, read_json, stem


def rows(path):
    path = Path(path)
    return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []


def plain_remote(remote):
    """A service record without the outputs' usage-cutoff file digests, which a lazy build adds and an eager one does
    not: the service's own record."""
    if not remote:
        return remote
    outputs = {ext: {k: v for k, v in out.items() if k != 'fileDigest'} for ext, out in remote['outputs'].items()}
    return dict(remote, outputs=outputs)


def raw_trace(tree, module):
    return read_json(stem(Path(tree), module).with_suffix('.trace'))


def trace(tree, module):
    saved = raw_trace(tree, module)
    if 'remote' in saved:
        saved['remote'] = plain_remote(saved['remote'])
    return saved


def local_path(tree, module, ext):
    base = Path(tree) / '.lake/build' / ('ir' if ext in ('c', 'bc', 'ltar') else 'lib/lean')
    return base / f'{module_path(module)}.{ext}'


def output_paths(tree, modules):
    for mod in modules:
        for ext, out in trace(tree, mod)['remote']['outputs'].items():
            yield local_path(tree, mod, ext), out['digest']


def materializations(log):
    return [f for row in rows(log) if row.get('method') == 'materialize' for f in row['params']['files']]


def requests(log, *method):
    print('\n'.join(r['method'] for r in rows(log) if 'method' in r and (not method or r['method'] in method)))


def runs(log, mnemonic, *targets):
    for row in rows(log):
        if row.get('method') != 'run':
            continue
        p = row['params']
        if p['mnemonic'] == mnemonic and (not targets or p['target'] in targets):
            print(p['target'] + ('!' if p.get('skipCacheLookup') else ''))


def materialized(log):
    print('\n'.join(sorted(build_relative(f['path']) for f in materializations(log))))


def build_relative(path):
    return ('/' + str(path)).split('/.lake/build/', 1)[-1]


def all_fetched(log, tree, *modules):
    want = {build_relative(path): value for path, value in output_paths(tree, modules)}
    fetched = materializations(log)
    actual = {build_relative(f['path']): f['digest'] for f in fetched}
    assert want and actual == want and len(actual) == len(fetched), (log, want, fetched)
    for mod in modules:
        held(tree, mod, *trace(tree, mod)['remote']['outputs'])


def held(tree, module, *present):
    rec = trace(tree, module)['remote']['outputs']
    assert rec and set(present) <= rec.keys(), (module, rec, present)
    for ext in rec:
        path = local_path(tree, module, ext)
        if ext in present:
            assert path.is_file(), path
            assert digest(path.read_bytes()) == rec[ext]['digest'], path
        else:
            assert not path.exists() and not Path(f'{path}.hash').exists(), path


def files(seed, tree, *module_exts):
    for spec in module_exts:
        mod, ext = spec.split(':')
        want, got = (local_path(t, mod, ext) for t in (seed, tree))
        assert want.read_bytes() == got.read_bytes(), (want, got)


def records(seed, tree, *modules):
    for mod in modules:
        want = trace(seed, mod)['remote']
        actual = trace(tree, mod)['remote']
        assert actual == want and actual['outputs'], (mod, actual, want)
    for path, want in output_paths(seed, modules):
        assert digest(path.read_bytes()) == want, (path, want)


def same_outputs(seed, tree, *modules):
    records(seed, tree, *modules)
    for path, want in output_paths(tree, modules):
        assert digest(path.read_bytes()) == want, (path, want)


def no_write(tree, *modules):
    for mod in modules:
        held(tree, mod)
    base = Path(tree) / '.lake/build'
    actual = {p for p in base.rglob('*') if p.is_file()}
    required = {stem(Path(tree), m).with_suffix('.trace') for m in modules}
    assert required <= actual, (tree, required - actual)
    stamps = {base / f'{kind}.stamps{suffix}' for kind in ('source', 'outputs') for suffix in ('', '.lock')}
    unexpected = actual - required - stamps
    assert all(p.suffix == '.log' for p in unexpected), (tree, unexpected)


def by_digest(log, tree, consumer, producer, *exts):
    rec = trace(tree, producer)['remote']['outputs']
    reqs = [r['params'] for r in rows(log) if r.get('method') == 'run' and r['params']['target'] == consumer]
    assert reqs, (log, consumer)
    for req in reqs:
        for ext in exts:
            # An action's input prefix identifies the package; local artifact paths are never sent.
            suffix = f'/{module_path(producer)}.{ext}'
            got = [i for i in req['inputs'] if i['rel'].endswith(suffix)]
            assert len(got) == 1 and got[0] == dict(rec[ext], rel=got[0]['rel']), (consumer, ext, got, rec[ext])


def lost_by_path(log, tree, consumer, producer, ext):
    """The consumer's first request takes the producer's `ext` file by its record's digest, and its last request, made
    once the service lost that blob, by path (the file is on this machine: `remakeLost`)."""
    rec = trace(tree, producer)['remote']['outputs']
    reqs = [r['params'] for r in rows(log) if r.get('method') == 'run' and r['params']['target'] == consumer]
    assert len(reqs) >= 2, (log, consumer)
    suffix = f'/{module_path(producer)}.{ext}'
    first = [i for i in reqs[0]['inputs'] if i['rel'].endswith(suffix)]
    last = [i for i in reqs[-1]['inputs'] if i['rel'].endswith(suffix)]
    assert len(first) == 1 and first[0] == dict(rec[ext], rel=first[0]['rel']), (consumer, ext, first, rec[ext])
    assert len(last) == 1 and last[0].get('path') and 'digest' not in last[0], (consumer, ext, last)


def hash_runs(log, tree, state, *modules):
    reqs = [r['params'] for r in rows(log) if r.get('method') == 'run' and r['params']['mnemonic'] == 'LakeHash']
    answers = [r for r in rows(log) if r.get('answer') == 'run']
    targets = Counter(f'{m}:hashes' for m in modules)
    assert Counter(p['target'] for p in reqs) == targets == Counter(r['target'] for r in answers), (log, targets)
    by_target = {r['target']: r['result'] for r in answers}
    for req in reqs:
        mod = req['target'].removesuffix(':hashes')
        want = trace(tree, mod)['remote']['outputs']
        assert not req['outputs'] and req['argv'][1:3] == ['--run', 'lakehash.lean'], req
        assert not req.get('env', {}).get('LEAN_PATH'), req
        assert {f['rel'] for f in req['files']} == {'lakehash.lean'}, req
        assert sorted(i['rel'] for i in req['inputs']) == sorted(req['argv'][3:]), req
        assert len(req['inputs']) == len(want), (req, want)
        for i in req['inputs']:
            ext = i['rel'].rsplit(f'/{module_path(mod)}.', 1)[-1]
            assert i == dict(want[ext], rel=i['rel']), i
        res = by_target[req['target']]
        assert res['cached'] == (state == 'cached') and res['exitCode'] == 0 and res['outputs'] is None, res
        lines = [line.split('\t') for line in res['stdout'].splitlines()]
        assert all(len(fd) == 32 and all(c in '0123456789abcdef' for c in fd) for _, _, fd in lines), res
        assert [p for p, num, _ in lines if num.isdecimal()] == req['argv'][3:], (res, req)


def action_cache(tree, log, cas, *modules):
    cache = Path(cas) / 'ac'
    module_keys = {trace(tree, mod)['remote']['action'].split('/')[0] for mod in modules}
    hash_keys = {r['result']['action'].split('/')[0] for r in rows(log) if r.get('answer') == 'run'}
    assert len(hash_keys) == len(modules) and not module_keys & hash_keys, (module_keys, hash_keys)
    assert {p.name for p in cache.iterdir()} == module_keys | hash_keys, cache
    for _, expected in output_paths(tree, modules):
        assert digest((Path(cas) / expected.split('/')[0]).read_bytes()) == expected, expected


def sha(data):
    return hashlib.sha256(data.encode()).hexdigest()


def normalize_tree(data, tree):
    return data.replace(str(Path(tree).resolve()), '<TREE>').replace(tree, '<TREE>')


def normalize(data, tree, sysroot):
    return normalize_tree(data, tree).replace(sysroot, '<SYSROOT>')


def text(file, tree, sysroot):
    sys.stdout.write(normalize(Path(file).read_text(), tree, sysroot))


def request_keys(log, tree, sysroot, methods='run,materialize'):
    params = sorted(normalize(json.dumps(r['params'], sort_keys=True), tree, sysroot)
                    for r in rows(log) if r.get('method') in methods.split(','))
    assert params, log
    print('REQUESTS', sha('\n'.join(params) + '\n'))


def trace_keys(tree, *modules):
    for mod in sorted(modules):
        saved = trace(tree, mod)
        saved.pop('log', None)
        norm = normalize_tree(json.dumps(saved, sort_keys=True), tree)
        print('KEYS', mod, saved['depHash'], sha(norm), saved['remote']['action'])


def trace_payload(seed, tree, *modules):
    for mod in modules:
        before, after = trace(seed, mod), trace(tree, mod)
        for field in ('depHash', 'outputs', 'remote'):
            assert before[field] == after[field], (mod, field, before[field], after[field])


def verdict(log, out, tree, sysroot, status):
    # Lake schedules independent jobs in either order. Keep each job's output together.
    blocks = []
    for line in normalize(Path(out).read_text(), tree, sysroot).splitlines():
        if line.startswith('Recorded compile times of '):
            continue
        # Progress position and wall time are not part of a job's verdict.
        line = re.sub(r'\[\d+/\d+\] ', '', line)
        line = re.sub(r' \(\d+(?:\.\d+)?m?s\)$', '', line)
        if re.match(r'^[✔✖ℹ⚠]+ |^(Built|Replayed|Building|Running) ', line) or not blocks:
            blocks.append([])
        blocks[-1].append(line)
    print('VERDICT exit', status)
    for block in sorted(blocks):
        for line in block:
            print('VERDICT', line)
    stable = ('kind', 'target', 'result', 'action', 'outputs', 'exitCode', 'terminationSignal',
              'stdoutDigest', 'stderrDigest', 'code', 'limits')
    log_rows = rows(log)
    assert log_rows, log
    for row in sorted(log_rows, key=lambda r: (r['kind'], r['target'])):
        print('VERDICT log', json.dumps({k: row[k] for k in stable}, sort_keys=True))


def fetch_once(log, digest_value):
    replies = [r for r in rows(log) if r.get('answer') == 'materialize']
    errors = [r['error'] for r in replies if 'error' in r]
    error, = errors
    assert error['code'] == 'UNAVAILABLE' and error['missing'] == [digest_value], error
    assert any(r.get('result', {}).get('written', 0) > 0 for r in replies), replies


def mappings(seed, tree, seed_cache, cache, *modules):
    for mod in modules:
        eager_trace, lazy_trace = trace(seed, mod), trace(tree, mod)
        assert eager_trace['depHash'] == lazy_trace['depHash'], (mod, eager_trace, lazy_trace)
        name = f"{lazy_trace['depHash']}.json"
        ref, actual = (read_json(Path(d) / 'outputs/cutoff' / name) for d in (seed_cache, cache))
        assert ref['data'] == actual['data'], (mod, ref, actual)
        assert plain_remote(ref['remote']) == plain_remote(actual['remote']) == lazy_trace['remote'], (mod, ref, actual)
        for descr in actual['data'].values():
            if isinstance(descr, str) and not descr.endswith('.usepack'):
                assert not (Path(cache) / 'artifacts' / descr).exists(), (mod, descr)


def saved_artifacts(cache, tree, *specs):
    artifacts = Path(cache) / 'artifacts'
    olean_parts = ('olean', 'olean.server', 'olean.private')
    output_keys = {'ilean': 'i', 'ir.sig': 'rs', 'ir': 'r', 'c': 'c', 'bc': 'b',
                   'usage': 'u', 'resolved': 'v'}
    for spec in specs:
        mod, ext = spec.split(':')
        saved = trace(tree, mod)
        outputs = saved['outputs']
        if ext in olean_parts:
            descr = outputs['o'][olean_parts.index(ext)]
        else:
            descr = outputs[output_keys[ext]]
        path = artifacts / descr
        expected = saved['remote']['outputs'][ext]['digest']
        actual = digest(path.read_bytes())
        assert actual == expected, (spec, path, expected, actual)


def cutoff(tree, parts, *modules):
    """With the usage cutoff on, a lazy result holds every output but its `.usage` and `.resolved`, which Lake fetched and
    packed, and its record holds each held output's usage-cutoff file digest, which a cutoff read takes for the file."""
    for mod in modules:
        rec = raw_trace(tree, mod)['remote']['outputs']
        assert {'olean', 'usage', 'resolved'} <= rec.keys(), (mod, rec)
        for ext, out in rec.items():
            path = local_path(tree, mod, ext)
            assert not path.exists() and not Path(f'{path}.hash').exists(), path
            if ext in ('usage', 'resolved'):
                part = Path(parts) / f"{mod}.{dict(usage='u', resolved='v')[ext]}"
                assert digest(part.read_bytes()) == out['digest'], part
            else:
                fd = out.get('fileDigest', '')
                assert len(fd) == 32 and all(c in '0123456789abcdef' for c in fd), (mod, ext, out)


def same_keys(seed_parts, parts, *modules):
    """The usage keys, `.usage` and `.resolved` of a lazy build equal an eager build's (`collect_record_parts`)."""
    for mod in modules:
        for part in ('k', 'u', 'v'):
            want, got = (Path(p) / f'{mod}.{part}' for p in (seed_parts, parts))
            assert want.is_file() and want.read_bytes() == got.read_bytes(), (mod, part, want, got)


def same_record(before, after, log, target):
    old, new = map(read_json, map(Path, (before, after)))
    assert plain_remote(old['remote']) == plain_remote(new['remote']) and old['remote']['outputs'], (old, new)
    assert old['depHash'] != new['depHash'], (old, new)
    row, = (r for r in rows(log) if (r['kind'], r['target']) == ('lean', target))
    assert row['action'] == old['remote']['action'], row
    assert row['outputs'] == {ext: out['digest'] for ext, out in old['remote']['outputs'].items()}, row
    assert row['exitCode'] is None, row


def service_files(tree, log, cas, target):
    req, = (r['params'] for r in rows(log) if r.get('method') == 'run' and r['params']['target'] == target)
    key, = (k for k, action in actions(Path(log)) if action['argv'] == req['argv'] and action['outputs'] == req['outputs'])
    result = read_json(Path(cas) / 'ac' / key)
    want = {}
    for out in result['outputs']:
        ext = out['rel'].split(f'/{module_path(target)}.', 1)[1]
        want[ext] = dict(digest=out['digest'], executable=out['executable'])
    assert want and trace(tree, target)['remote'] == dict(action=result['action'], outputs=want), (tree, want)
    held(tree, target, *want)


def promotion(tree, log, seed_parts, *modules):
    requested = {f['path'] for f in materializations(log)}
    for mod in modules:
        rec = trace(tree, mod)['remote']['outputs']
        assert rec, mod
        for ext, out in rec.items():
            path = local_path(tree, mod, ext)
            assert any(build_relative(x) == build_relative(path) for x in requested), (path, requested)
            if ext in ('usage', 'resolved'):
                path = Path(seed_parts) / f"{mod}.{dict(usage='u', resolved='v')[ext]}"
            assert digest(path.read_bytes()) == out['digest'], path


def setup_paths(setup_file, tree):
    setup = read_json(Path(setup_file))

    def paths(value):
        if isinstance(value, str):
            yield value
        elif isinstance(value, list):
            for item in value:
                yield from paths(item)
        elif isinstance(value, dict):
            for item in value.values():
                yield from paths(item)

    arts = list(paths(setup['importArts']))
    assert arts and any(p.endswith('/T/B.olean') for p in arts), (setup_file, setup)
    for path in arts + setup['dynlibs']:
        assert (Path(tree) / path).is_file(), (setup_file, path)


def sandbox_result(expected, got, expected_tree, tree, sysroot):
    # The sandbox shim, child builds, and an explicit --inadvisably-no-sandbox print their
    # own notices. Keep the actual checker/exporter output, including stderr diagnostics.
    def messages(label, root, ext):
        data = normalize(Path(f'{label}.{ext}').read_text(), root, sysroot)
        return [line for line in data.splitlines() if not re.match(
            r'WARNING: (THIS IS NOT REAL BWRAP|Sandbox disabled)|'
            r'^[✔✖ℹ⚠⊘] \[\d+/\d+\]|^Build completed successfully|^lake: remote:|^Nothing to build\.',
            line)]

    for ext in ('stdout', 'stderr'):
        a, b = messages(expected, expected_tree, ext), messages(got, tree, ext)
        assert a == b, (ext, a, b)


def remote_digest(tree, module, ext):
    print(trace(tree, module)['remote']['outputs'][ext]['digest'])


COMMANDS = {f.__name__.replace('_', '-'): f for f in (
    requests, runs, materialized, held, files, records, same_outputs, no_write, by_digest, lost_by_path,
    hash_runs, action_cache, text, request_keys, trace_keys, trace_payload, verdict, fetch_once, mappings,
    saved_artifacts, cutoff, same_keys, same_record, service_files, promotion, setup_paths, all_fetched, sandbox_result,
)}
COMMANDS['digest'] = remote_digest

if __name__ == '__main__':
    COMMANDS[sys.argv[1]](*sys.argv[2:])
