#!/usr/bin/env python3
"""mark_archive.py MAPPING OUT: writes to OUT the archive that the shared cache's mapping file MAPPING names, with
`"fromRemoteCache": true` added to the trace that it holds.

It stands for an archive packed outside Lake: leantar's pack keeps only a trace's `schemaVersion`, `depHash`, `log`
and `outputs`, but its unpack writes every key of a trace that the archive holds as JSON.

The archive's trace entry (after the trace's file name and a NUL, up to the `.olean` entry) is replaced with a JSON
entry: a zero byte, the length of a zstd frame (little-endian u64) and the frame. The helper unpacks both archives with
the toolchain's leantar and checks that only the trace changed, by the mark; otherwise it fails with the layout.
"""
import json, struct, subprocess, sys, tempfile
from compression import zstd
from pathlib import Path

LEANTAR = Path(subprocess.check_output(['lean', '--print-prefix'], text=True).strip()) / 'bin' / 'leantar'


def unpack(archive):
    """Each file that `archive` holds, by name, as `leantar -x -j -` writes it with the input hash 0."""
    with tempfile.TemporaryDirectory() as d:
        dirs = [Path(d) / 'lib', Path(d) / 'ir']
        for p in dirs:
            p.mkdir()
        spec = json.dumps([{'file': str(archive), 'hash': '0' * 16}])
        subprocess.run([LEANTAR, '-C', dirs[0], '-C', dirs[1], '-x', '-j', '-'], input=spec, text=True, check=True)
        return {p.name: p.read_bytes() for base in dirs for p in base.iterdir()}


def main():
    mapping, out = map(Path, sys.argv[1:])
    sha, = json.loads(mapping.read_text())['sha256'].values()
    archive = mapping.parent.parent / 'a' / f'{sha}.art'
    data = archive.read_bytes()
    name_end = data.find(b'.trace\0') + len(b'.trace')
    name_start = name_end
    while name_start > 0 and 0x20 < data[name_start - 1] < 0x7f:
        name_start -= 1
    name = data[name_start:name_end]
    entry_end = data.find(b'\0' + name[:-len(b'.trace')] + b'.olean\0', name_end)

    def fail(why):
        sys.exit(f'{mapping}: {why}; first 64 bytes {data[:64].hex()}, trace name {name!r}, trace entry '
                 f'{name_end + 1}..{entry_end}')

    if name_end < len(b'.trace') or entry_end < 0:
        fail('no trace entry before an `.olean` entry')
    files = unpack(archive)
    trace = json.loads(files.pop(name.decode()))
    if 'fromRemoteCache' in trace:
        fail('the trace has the mark already')
    marked = dict(trace, fromRemoteCache=True)
    del marked['depHash']
    frame = zstd.compress(json.dumps(marked, separators=(',', ':')).encode())
    out.write_bytes(data[:name_end + 1] + b'\0' + struct.pack('<Q', len(frame)) + frame + data[entry_end:])
    got = unpack(out)
    got_trace = json.loads(got.pop(name.decode()))
    if got != files or got_trace != dict(trace, fromRemoteCache=True):
        fail(f'the marked archive unpacks to other files or trace: {got_trace}')
    print(f'{out} is the archive of {mapping} with the shared-cache mark in its trace {name.decode()}')


if __name__ == '__main__':
    main()
