#!/usr/bin/env python3
# Copyright (c) 2026 Theorem Labs. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

import glob
import hashlib
import json
import os
import stat
import sys
from pathlib import Path


def rows(path):
    return [json.loads(line) for line in Path(path).read_text().splitlines() if line.strip()]


def digest(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def trace(path):
    return json.loads(Path(str(path) + '.trace').read_text())


def outputs(path):
    return dict(rows(path)[1:])


def requests(path, target):
    return [r['params'] for r in rows(path) if r.get('method') == 'run'
            and r['params'].get('target') == target]


def main():
    command, *args = sys.argv[1:]
    if command == 'runs':
        log, target, count = args
        found = requests(log, target)
        assert len(found) == int(count), (target, len(found), count)
    elif command == 'retain-mappings':
        directory, *keep = args
        paths = {Path(path) for path in keep}
        assert paths and all(path.is_file() for path in paths), paths
        for path in Path(directory).glob('*.json'):
            if path not in paths:
                path.unlink()
    elif command == 'no-materialize':
        log, path = args
        path = Path(path).resolve()
        found = [item for row in rows(log) if row.get('method') == 'materialize'
                 for item in row['params']['files'] if Path(item['path']).resolve() == path]
        assert not found, (path, found)
    elif command == 'same-file':
        first, second = map(Path, args)
        assert first.name == second.name, (first, second)
        assert digest(first) == digest(second), (first, second)
        assert stat.S_IMODE(first.stat().st_mode) == stat.S_IMODE(second.stat().st_mode), (first, second)
    elif command == 'different-file':
        first, second = args
        assert digest(first) != digest(second), (first, second)
    elif command == 'input':
        log, target, local, reference, kind = args
        found = requests(log, target)
        assert len(found) == 1, (target, len(found))
        inputs = [item for item in found[0]['inputs'] if Path(item['rel']).name == Path(local).name]
        assert inputs, (target, local, found[0]['inputs'])
        for item in inputs:
            if kind == 'path':
                assert item.get('path') and 'digest' not in item, item
                assert Path(item['path']).resolve() == Path(local).resolve(), item
                assert digest(item['path']) == digest(reference), item
                assert bool(os.stat(item['path']).st_mode & 0o111) == bool(os.stat(reference).st_mode & 0o111), item
            else:
                assert 'path' not in item and item.get('digest'), item
                content = Path(local).read_bytes()
                assert item['digest'] == f'{hashlib.sha256(content).hexdigest()}/{len(content)}', item
    elif command in ('same-key', 'different-key'):
        first, second = args
        a = json.loads(Path(first).read_text())['depHash']
        b = json.loads(Path(second).read_text())['depHash']
        assert (a == b) == (command == 'same-key'), (first, a, second, b)
    elif command == 'mapping':
        store, path = args
        print(Path(store) / (trace(path)['depHash'] + '.json'))
    elif command == 'mapping-target':
        path, target = args
        mapping = json.loads(Path(path).read_text())
        assert mapping.get('target') == target, (path, mapping.get('target'), target)
    elif command == 'record':
        plain, built, cache, out = args
        p, b = trace(plain), trace(built)
        assert p['depHash'] != b['depHash'], (p, b)
        assert b.get('remote'), b
        entries = glob.glob(os.path.join(cache, 'outputs', '*', b['depHash'] + '.json'))
        assert len(entries) == 1, entries
        entry = json.loads(Path(entries[0]).read_text())
        assert entry['data'] == b['outputs'] and entry.get('remote') == b['remote'], entry
        result = outputs(out)
        assert result.get(b['depHash']) == b['outputs'], (b, result)
        assert p['depHash'] not in result, (p, result)
        assert not glob.glob(os.path.join(cache, 'outputs', '*', p['depHash'] + '.json'))
    elif command == 'unrecorded':
        plain, built, cache, out = args
        p = trace(plain)
        path = Path(built + '.trace')
        if path.exists():
            b = json.loads(path.read_text())
            assert b['depHash'] != p['depHash'], (p, b)
        assert not glob.glob(os.path.join(cache, 'outputs', '*', p['depHash'] + '.json'))
        assert p['depHash'] not in outputs(out), p
    else:
        raise ValueError(command)


if __name__ == '__main__':
    main()
