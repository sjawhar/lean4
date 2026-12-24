#!/usr/bin/env python3
"""The truth of a usage capture (LINUX-2693): per module of a CI run of theorem-labs/machcsl-riscv, whether its
source changed between the run's base and head, and whether its fresh compiles' outputs differ.

Usage:
  truth.py outputs TREE OUT.json
  truth.py records TREE OUT.tar.zst EXT...
  truth.py count [--json] ARCHIVE...
  truth.py manifest TREE
  truth.py store STORE_ROOT OUT.tar.zst
  truth.py decisions DECISIONS.jsonl
  truth.py truth --base OUTPUTS --head OUTPUTS [--aa OUTPUTS] [--records PHASE=ARCHIVE]... --tsv OUT --summary OUT
  truth.py selftest

`outputs` reads every package build directory of a built TREE (`.lake/build` of the root, of each path dependency and
of each package under `.lake/packages`). For each module with an `.olean` it writes the SHA-256 of each output kind of
COMPARED, the messages of its trace's log among them, the path and SHA-256 of its source file, and the local hash
Lake's trace holds (the hash of the module's inputs other than its imports), when it holds one. The source file is the
input of the trace named by the module's path; without one it is the only file of the package named so, else unknown.

`records` packs every file under those build directories whose name ends in `.EXT` for one of the EXTs into a
zstd-compressed tar (paths relative to TREE), so one capture collects whatever records the toolchain writes. `count`
reads archives back and counts their records by extension; an archive that holds no record, or cannot be read, reads
UNKNOWN. `manifest` prints the SHA-256 and file count of a source tree as extracted.

`store` packs a usage store (`usage/v1`: `idx/`, `ctl/`, `cas/`) without its output blobs: the index and control
files, the entries the indexes name, and the records each entry names (trace, contrib, reads, times, commands). It
reads UNKNOWN when there is no store. `decisions` counts a build's decision records (`LAKE_USAGE_DECISIONS`) that keep
and that compile; it reads UNKNOWN when there is no file.

`truth` compares the base build's outputs with the head build's, and the head build's with its second build (the A/A
build) when given, and writes one line per module of either build (TSV, header first) and a summary (JSON). A module's
class is the first that applies:
  only-base, only-head   it has outputs in one build only
  source-changed         its source file's bytes differ
  unknown                its source file was not found in a build
  nondeterministic       its two head builds' outputs differ (never counted as known-changed)
  known-changed          same source, and its head outputs differ from its base outputs
  outputs-equal          same source and the same outputs
Without an A/A build no module is nondeterministic, and each figure that needs one reads UNKNOWN. The summary splits the
known-changed modules by whether the A/A build agrees or is missing (`known_changed_aa`) and by Lake's local hash
(`known_changed_own_inputs`). When the base or the head build holds no module, every figure reads UNKNOWN.

Exit: 0; 1 when `selftest` fails; 2 when an input is refused; 3 when `count`, `store` or `decisions` reads UNKNOWN, or
`truth` compares builds of which one holds no module.
"""
import contextlib
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

UNKNOWN = 'UNKNOWN'
OUTPUTS_FORMAT = 'usage-capture-outputs 1'
SUMMARY_FORMAT = 'usage-capture-truth 1'
# The outputs a keep reuses, as the usage-cutoff harnesses compare them (tests/lake/tests/usageCutoffCompiled).
LIB_KINDS = ('olean', 'olean.server', 'olean.private', 'ilean', 'ir', 'ir.sig')
COMPARED = LIB_KINDS + ('c', 'messages')
MESSAGE_LEVELS = ('info', 'warning', 'error')
CLASSES = ('only-base', 'only-head', 'source-changed', 'unknown', 'nondeterministic', 'known-changed', 'outputs-equal')
TSV_COLUMNS = ('module', 'package', 'class', 'source_changed', 'own_inputs_changed', 'outputs_equal', 'aa_equal',
               'kinds_differ', 'aa_kinds_differ', 'base_outputs', 'head_outputs', 'aa_outputs', 'base_source',
               'head_source')


class Refusal(Exception):
    pass


def file_sha256(path):
    h = hashlib.sha256()
    try:
        with open(path, 'rb') as f:
            for block in iter(lambda: f.read(1 << 20), b''):
                h.update(block)
    except FileNotFoundError:
        return None
    return h.hexdigest()


def canonical_sha256(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(',', ':')).encode()).hexdigest()


def build_dirs(tree):
    """The `.lake/build` directories of the root package and of every package Lake built in the tree."""
    found = []
    for root, dirs, _ in os.walk(tree):
        if os.path.basename(root) == '.lake':
            if 'build' in dirs:
                found.append(Path(root) / 'build')
            dirs[:] = [d for d in dirs if d == 'packages']
        else:
            dirs.sort()
    return sorted(found)


# ---------------------------------------------------------------------------------------------------------------------
# outputs

class SourceIndex:
    """The `.lean` files of each package directory, outside its build output and other packages' directories, by every
    suffix of their path that starts at a path component, without the extension."""

    def __init__(self, packages):
        self.packages = sorted(packages)
        self.index = {}

    def candidates(self, pkg, rel):
        if pkg not in self.index:
            others = {p for p in self.packages if p != pkg and pkg in p.parents}
            files = {}
            for root, dirs, names in os.walk(pkg):
                here = Path(root)
                if here.name == '.lake':
                    dirs[:] = [d for d in dirs if d not in ('build', 'packages')]
                dirs[:] = [d for d in dirs if here / d not in others and d != '.git']
                for name in names:
                    if name.endswith('.lean'):
                        parts = (here / name).relative_to(pkg).with_suffix('').parts
                        for i in range(len(parts)):
                            files.setdefault('/'.join(parts[i:]), []).append(here / name)
            self.index[pkg] = files
        return self.index[pkg].get(rel, [])


def read_trace(path):
    try:
        with open(path, 'rb') as f:
            trace = json.loads(f.read())
    except FileNotFoundError:
        return None
    except ValueError:
        raise Refusal(f'{path} is not JSON') from None
    return trace if isinstance(trace, dict) else None


def trace_source(trace, rel, pkg, tree):
    """The source file a module's trace names as an input: the leaf input whose caption is a path ending in REL.lean."""
    want = rel + '.lean'
    for entry in trace.get('inputs') or ():
        if not (isinstance(entry, list) and len(entry) == 2 and isinstance(entry[0], str)):
            continue
        caption = entry[0]
        if caption != want and not caption.endswith('/' + want):
            continue
        path = Path(caption)
        for candidate in ([path] if path.is_absolute() else [pkg / path, tree / path]):
            if candidate.is_file():
                return candidate
    return None


def trace_messages(trace):
    log = trace.get('log') or []
    return [[e.get('level'), e.get('message')] for e in log if isinstance(e, dict) and e.get('level') in MESSAGE_LEVELS]


def collect_outputs(tree):
    tree = Path(tree).resolve()
    builds = build_dirs(tree)
    sources = SourceIndex(b.parent.parent for b in builds)
    modules = {}
    for build in builds:
        pkg = build.parent.parent
        lib, ir = build / 'lib/lean', build / 'ir'
        for olean in sorted(lib.rglob('*.olean')):
            rel_path = olean.relative_to(lib).with_suffix('')
            module = '.'.join(rel_path.parts)
            if module in modules:
                raise Refusal(f'{module} has outputs in two package build directories')
            stem = str(lib / rel_path)
            outputs = {kind: file_sha256(f'{stem}.{kind}') for kind in LIB_KINDS}
            outputs['c'] = file_sha256(f'{ir / rel_path}.c')
            trace = read_trace(f'{stem}.trace')
            outputs['messages'] = None if trace is None else canonical_sha256(trace_messages(trace))
            rel = '/'.join(rel_path.parts)
            source, how = (trace_source(trace, rel, pkg, tree), 'trace') if trace is not None else (None, None)
            if source is None:
                found = sources.candidates(pkg, rel)
                source, how = (found[0], 'search') if len(found) == 1 else (None, 'ambiguous' if found else 'none')
            local = trace.get('localHash') if trace is not None else None
            modules[module] = {
                'package': str(pkg.relative_to(tree)), 'outputs': outputs,
                'source': None if source is None else {'path': str(source.relative_to(tree)) if tree in source.parents
                                                       else str(source), 'sha256': file_sha256(source)},
                'source_how': how, 'local': None if local is None else str(local)}
    return {'format': OUTPUTS_FORMAT, 'tree': str(tree), 'build_dirs': [str(b.relative_to(tree)) for b in builds],
            'modules': modules}


def cmd_outputs(args):
    tree, out = args
    data = collect_outputs(tree)
    Path(out).write_text(json.dumps(data, sort_keys=True, separators=(',', ':')) + '\n')
    hows = {}
    for m in data['modules'].values():
        hows[m['source_how']] = hows.get(m['source_how'], 0) + 1
    n = len(data['modules'])
    print(f'{out}: {n if n else UNKNOWN + ": no module has an .olean under " + tree} modules; sources {hows}')
    return 0 if n else 3


# ---------------------------------------------------------------------------------------------------------------------
# records

def record_ext(name, exts):
    base = name.rsplit('/', 1)[-1]
    for ext in sorted(exts, key=len, reverse=True):
        if base.endswith('.' + ext):
            return ext
    return None


def pack_records(tree, out, exts):
    tree = Path(tree).resolve()
    members = sorted(p for b in build_dirs(tree) for p in b.rglob('*')
                     if p.is_file() and record_ext(p.name, exts) is not None)
    counts = {ext: 0 for ext in exts}
    with open(out, 'wb') as sink:
        proc = subprocess.Popen(['zstd', '-q', '-T0', '-3', '-c'], stdin=subprocess.PIPE, stdout=sink)
        with tarfile.open(fileobj=proc.stdin, mode='w|') as tar:
            for path in members:
                tar.add(str(path), arcname=str(path.relative_to(tree)))
                counts[record_ext(path.name, exts)] += 1
        proc.stdin.close()
        if proc.wait():
            raise Refusal('zstd failed packing the records')
    return counts


def cmd_records(args):
    if len(args) < 3:
        raise Refusal('records TREE OUT.tar.zst EXT...')
    tree, out, exts = args[0], args[1], [e.lstrip('.') for e in args[2:]]
    counts = pack_records(tree, out, exts)
    print(json.dumps(counts, sort_keys=True))
    return 0


def drain(stream):
    """Reads a stream to its end: tarfile stops at a tar's end marker, and zstd, still writing the record padding after
    it, would die of SIGPIPE when the pipe closed early."""
    for _ in iter(lambda: stream.read(1 << 20), b''):
        pass


def count_archive(path, exts=None):
    """{extension: records} of a records archive, or the reason it reads UNKNOWN."""
    proc = subprocess.Popen(['zstd', '-dc', '-q', str(path)], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    counts, error = {}, None
    try:
        with tarfile.open(fileobj=proc.stdout, mode='r|') as tar:
            for member in tar:
                if member.isfile():
                    ext = record_ext(member.name, exts) if exts else member.name.rsplit('/', 1)[-1].partition('.')[2]
                    counts[ext or 'other'] = counts.get(ext or 'other', 0) + 1
        drain(proc.stdout)
    except (tarfile.TarError, OSError, EOFError) as e:
        error = f'{type(e).__name__}: {e}'
    finally:
        proc.stdout.close()
        err = proc.stderr.read().decode(errors='replace').strip()
        proc.stderr.close()
        if proc.wait() and error is None:
            error = f'zstd exited {proc.returncode}: {err}'
    if error is not None:
        return f'{UNKNOWN}: {path}: unreadable ({error})'
    if not counts:
        return f'{UNKNOWN}: {path}: holds no record'
    return counts


def cmd_count(args):
    as_json = args[:1] == ['--json']
    paths = args[1:] if as_json else args
    if not paths:
        raise Refusal('count [--json] ARCHIVE...')
    results = {p: count_archive(p) for p in paths}
    if as_json:
        print(json.dumps(results, sort_keys=True))
    else:
        for p, r in results.items():
            print(r if isinstance(r, str) else f'{p}: {sum(r.values())} records ({", ".join(f"{k} {v}" for k, v in sorted(r.items()))})')
    return 3 if any(isinstance(r, str) for r in results.values()) else 0


# ---------------------------------------------------------------------------------------------------------------------
# the usage store and the decision records

HEX64 = re.compile(r'[0-9a-f]{64}')
ENTRY_RECORDS = ('trace', 'contrib', 'reads', 'times', 'commands')
# The older decision records' terminal results (Lake.DecisionRecord at 764f1d7a): a fresh compile, or outputs reused
OLD_COMPILED = ('compiled', 'compileFailed')
OLD_REUSED = ('kept', 'traceReuse', 'inputHashRestore', 'archiveUnpack', 'serviceHit', 'indexRestore')


@contextlib.contextmanager
def zstd_members(path):
    """The names of the files of a zstd-compressed tar."""
    proc = subprocess.Popen(['zstd', '-dc', '-q', str(path)], stdout=subprocess.PIPE)
    try:
        with tarfile.open(fileobj=proc.stdout, mode='r|') as tar:
            yield (m.name for m in tar if m.isfile())
    finally:
        drain(proc.stdout)
        proc.stdout.close()
        proc.wait()


def pack_store(root, out):
    """A store's (`usage/v1`) index, control, entries and the records its entries name, without the output blobs, as a
    zstd-compressed tar (paths relative to `root`); the counts, or why it reads UNKNOWN."""
    root = Path(root)
    if not root.is_dir():
        return f'{UNKNOWN}: {root}: no usage store'
    idx = sorted(p for p in (root / 'idx').glob('*') if p.is_file())
    ctl = sorted(p for p in (root / 'ctl').glob('*') if p.is_file())
    cas = {p.name for p in (root / 'cas').glob('*') if p.is_file()}
    entries, records, outputs = set(), set(), set()
    try:
        for p in idx:
            names = json.loads(p.read_bytes())
            if not (isinstance(names, list) and all(isinstance(n, str) and HEX64.fullmatch(n) for n in names)):
                return f'{UNKNOWN}: {p}: not a list of entry names'
            entries.update(names)
        for name in sorted(entries & cas):
            entry = json.loads((root / 'cas' / name).read_bytes())
            for key in ENTRY_RECORDS:
                if isinstance(entry.get(key), str):
                    records.add(entry[key])
            outputs.update(v for v in (entry.get('outputs') or {}).values() if isinstance(v, str))
    except (ValueError, AttributeError) as e:
        return f'{UNKNOWN}: {root}: an index or entry does not parse ({e})'
    kept = sorted(entries & cas) + sorted((records - entries) & cas)
    with open(out, 'wb') as sink:
        proc = subprocess.Popen(['zstd', '-q', '-T0', '-3', '-c'], stdin=subprocess.PIPE, stdout=sink)
        with tarfile.open(fileobj=proc.stdin, mode='w|') as tar:
            for p in idx + ctl + [root / 'cas' / n for n in kept]:
                tar.add(str(p), arcname=str(p.relative_to(root)))
        proc.stdin.close()
        if proc.wait():
            raise Refusal('zstd failed packing the store')
    return {'idx': len(idx), 'ctl': len(ctl), 'entries': len(entries & cas),
            'record_blobs': len((records - entries) & cas),
            'missing_blobs': len((entries | records) - cas),
            'output_blobs_left_out': len((outputs - records - entries) & cas),
            'other_blobs_left_out': len(cas - entries - records - outputs)}


def count_decisions(path):
    """Keeps and compiles in a decision-record file: S1's DECISION.json lines by `verdict`, the older records by a
    terminal record's `result` (OLD_COMPILED is a compile, OLD_REUSED a keep or a restore, any other `other`)."""
    counts = {'records': 0, 'keep': 0, 'compile': 0, 'other': 0}
    try:
        with open(path) as f:
            for line in f:
                if not line.strip():
                    continue
                r = json.loads(line)
                counts['records'] += 1
                if 'verdict' in r:
                    kind = r['verdict'] if r['verdict'] in ('keep', 'compile') else 'other'
                elif r.get('kind') == 'terminal':
                    result = r.get('result')
                    kind = 'compile' if result in OLD_COMPILED else 'keep' if result in OLD_REUSED else 'other'
                else:
                    kind = 'other'
                counts[kind] += 1
    except FileNotFoundError:
        return f'{UNKNOWN}: {path}: no decision records'
    except (ValueError, AttributeError) as e:
        return f'{UNKNOWN}: {path}: unreadable ({e})'
    return counts


def cmd_store(args):
    root, out = args
    counts = pack_store(root, out)
    print(json.dumps(counts, sort_keys=True))
    return 3 if isinstance(counts, str) else 0


def cmd_decisions(args):
    (path,) = args
    counts = count_decisions(path)
    print(json.dumps(counts, sort_keys=True))
    return 3 if isinstance(counts, str) else 0


# ---------------------------------------------------------------------------------------------------------------------
# manifest

def manifest(tree):
    tree = Path(tree)
    h, n = hashlib.sha256(), 0
    for root, dirs, names in os.walk(tree):
        dirs.sort()
        for name in sorted(names + [d for d in dirs if os.path.islink(os.path.join(root, d))]):
            path = Path(root) / name
            rel = path.relative_to(tree).as_posix()
            if path.is_symlink():
                line = f'{rel}\tlink\t{os.readlink(path)}'
            else:
                line = f'{rel}\t{"x" if os.access(path, os.X_OK) else "f"}\t{file_sha256(path)}'
            h.update(line.encode() + b'\n')
            n += 1
    return {'files': n, 'sha256': h.hexdigest()}


def cmd_manifest(args):
    (tree,) = args
    m = manifest(tree)
    print(json.dumps(m, sort_keys=True))
    return 0 if m['files'] else 3


# ---------------------------------------------------------------------------------------------------------------------
# truth

def load_outputs(path):
    with open(path, 'rb') as f:
        data = json.loads(f.read())
    if not isinstance(data, dict) or data.get('format') != OUTPUTS_FORMAT:
        raise Refusal(f'{path} is not a `{OUTPUTS_FORMAT}` file')
    return data['modules']


def differing(a, b):
    return [k for k in COMPARED if a['outputs'].get(k) != b['outputs'].get(k)]


def same(a, b):
    """'yes', 'no' or UNKNOWN for two optional values."""
    if a is None or b is None:
        return UNKNOWN
    return 'yes' if a == b else 'no'


def classify(base, head, aa):
    """The TSV row of one module (any of its three entries may be None)."""
    row = {'class': None, 'source_changed': UNKNOWN, 'own_inputs_changed': UNKNOWN, 'outputs_equal': UNKNOWN,
           'aa_equal': UNKNOWN, 'kinds_differ': '', 'aa_kinds_differ': ''}
    if base is None or head is None:
        row['class'] = 'only-base' if head is None else 'only-head'
        return row
    src = same((base['source'] or {}).get('sha256'), (head['source'] or {}).get('sha256'))
    row['source_changed'] = {'yes': 'no', 'no': 'yes'}.get(src, UNKNOWN)
    row['own_inputs_changed'] = {'yes': 'no', 'no': 'yes'}.get(same(base['local'], head['local']), UNKNOWN)
    kinds = differing(base, head)
    row['outputs_equal'], row['kinds_differ'] = ('no' if kinds else 'yes'), ','.join(kinds)
    if aa is not None:
        aa_kinds = differing(head, aa)
        row['aa_equal'], row['aa_kinds_differ'] = ('no' if aa_kinds else 'yes'), ','.join(aa_kinds)
    if row['source_changed'] == 'yes':
        row['class'] = 'source-changed'
    elif row['source_changed'] == UNKNOWN:
        row['class'] = 'unknown'
    elif row['aa_equal'] == 'no':
        row['class'] = 'nondeterministic'
    else:
        row['class'] = 'known-changed' if kinds else 'outputs-equal'
    return row


def compute_truth(base, head, aa=None, records=None):
    rows = []
    for module in sorted(set(base) | set(head)):
        b, h = base.get(module), head.get(module)
        a = aa.get(module) if aa is not None else None
        row = classify(b, h, a)
        entry = h or b
        row.update(module=module, package=entry['package'],
                   base_outputs=canonical_sha256(b['outputs']) if b else '',
                   head_outputs=canonical_sha256(h['outputs']) if h else '',
                   aa_outputs=canonical_sha256(a['outputs']) if a else '',
                   base_source=((b or {}).get('source') or {}).get('sha256') or '',
                   head_source=((h or {}).get('source') or {}).get('sha256') or '')
        rows.append(row)
    summary = {'format': SUMMARY_FORMAT, 'modules': {'base': len(base), 'head': len(head),
                                                      'aa': len(aa) if aa is not None else f'{UNKNOWN}: no A/A build'}}
    empty = [side for side, m in (('base', base), ('head', head)) if not m]
    no_aa = f'{UNKNOWN}: no A/A build'
    if empty:
        why = f'{UNKNOWN}: the {" and ".join(empty)} build holds no module'
        summary.update(classes={c: why for c in CLASSES}, known_changed=why, known_changed_own_inputs=why,
                       known_changed_aa=why, nondeterministic=why, aa_differ=why, known_changed_modules=[],
                       nondeterministic_modules=[])
    else:
        classes = {c: sum(1 for r in rows if r['class'] == c) for c in CLASSES}
        known = [r for r in rows if r['class'] == 'known-changed']
        own = {k: sum(1 for r in known if r['own_inputs_changed'] == v) for k, v in
               (('same', 'no'), ('changed', 'yes'), ('unknown', UNKNOWN))}
        nondet = [r['module'] for r in rows if r['class'] == 'nondeterministic']
        if aa is None:
            classes['nondeterministic'] = no_aa
        summary.update(
            classes=classes, known_changed=len(known), known_changed_own_inputs=own,
            known_changed_aa={'agree': sum(1 for r in known if r['aa_equal'] == 'yes'),
                              'unknown': sum(1 for r in known if r['aa_equal'] == UNKNOWN)},
            nondeterministic=len(nondet) if aa is not None else no_aa,
            aa_differ=sum(1 for r in rows if r['aa_equal'] == 'no') if aa is not None else no_aa,
            known_changed_modules=[r['module'] for r in known], nondeterministic_modules=nondet)
    hows = {}
    for side, m in (('base', base), ('head', head)):
        for v in m.values():
            key = f'{side}:{v["source_how"]}'
            hows[key] = hows.get(key, 0) + 1
    summary['source_lookup'] = hows
    if records is not None:
        summary['records'] = {phase: count_archive(path) for phase, path in records.items()}
    return rows, summary


def write_tsv(rows, out):
    with open(out, 'w') as f:
        f.write('\t'.join(TSV_COLUMNS) + '\n')
        for r in rows:
            f.write('\t'.join(str(r[c]) for c in TSV_COLUMNS) + '\n')


def cmd_truth(args):
    opts = {'records': {}}
    it = iter(args)
    for a in it:
        if a in ('--base', '--head', '--aa', '--tsv', '--summary'):
            opts[a[2:]] = next(it, None)
        elif a == '--records':
            phase, sep, path = (next(it, None) or '').partition('=')
            if not sep:
                raise Refusal('--records takes PHASE=ARCHIVE')
            opts['records'][phase] = path
        else:
            raise Refusal(f'unknown argument {a!r}')
    for key in ('base', 'head', 'tsv', 'summary'):
        if not opts.get(key):
            raise Refusal(f'truth needs --{key}')
    base, head = load_outputs(opts['base']), load_outputs(opts['head'])
    aa = load_outputs(opts['aa']) if opts.get('aa') else None
    rows, summary = compute_truth(base, head, aa, opts['records'] or None)
    write_tsv(rows, opts['tsv'])
    Path(opts['summary']).write_text(json.dumps(summary, indent=1, sort_keys=True) + '\n')
    for key in ('modules', 'classes', 'known_changed', 'known_changed_aa', 'known_changed_own_inputs',
                'nondeterministic', 'aa_differ', 'source_lookup', 'records'):
        if key in summary:
            print(f'{key}: {json.dumps(summary[key], sort_keys=True)}')
    return 3 if not base or not head else 0


# ---------------------------------------------------------------------------------------------------------------------
# selftest

def selftest():
    """Builds small trees shaped as Lake leaves them and checks every class, the planted output difference, the source
    lookup and the UNKNOWN readings."""
    failures = []

    def check(what, ok):
        print(f'{"ok  " if ok else "FAIL"} {what}')
        if not ok:
            failures.append(what)

    work = Path(tempfile.mkdtemp(prefix='truth-selftest.'))
    try:
        def module(tree, name, src, olean, trace=True, srcdir='', pkg=''):
            rel = name.replace('.', '/')
            pdir = tree / pkg
            source = pdir / srcdir / f'{rel}.lean'
            source.parent.mkdir(parents=True, exist_ok=True)
            source.write_text(src)
            lib = pdir / '.lake/build/lib/lean'
            stem = lib / rel
            stem.parent.mkdir(parents=True, exist_ok=True)
            for kind in ('olean', 'ilean'):
                Path(f'{stem}.{kind}').write_bytes(olean.encode() + kind.encode())
            Path(f'{stem}.usage').write_text('{}')
            if trace:
                Path(f'{stem}.trace').write_text(json.dumps({
                    'inputs': [['deps', [['Other.lean', '1']]], [str(source.relative_to(pdir)), '7']],
                    'localHash': '11', 'log': [{'level': 'warning', 'message': 'w'}, {'level': 'trace', 'message': 't'}]}))

        trees = {}
        for side in ('base', 'head', 'aa'):
            t = trees[side] = work / side
            module(t, 'P.Same', 'same', 'S')
            module(t, 'P.Changed', 'same', 'C1' if side == 'base' else 'C2')
            module(t, 'P.Edited', 'old' if side == 'base' else 'new', 'E' + side)
            module(t, 'P.Flaky', 'same', 'F' + side)
            module(t, 'Gen.G', 'gen', 'G', srcdir='.lake/gen')
            module(t, 'Q.Dep', 'dep', 'D', pkg='.lake/packages/q')
            module(t, 'P.NoTrace', 'nt', 'N', trace=False)
            (t / 'docs').mkdir(exist_ok=True)
            if side != 'base':
                module(t, 'P.New', 'new', 'N2')
        # a second file of the same path in the package, which no trace disambiguates for P.NoTrace in base
        (trees['base'] / 'docs/P').mkdir(parents=True, exist_ok=True)
        (trees['base'] / 'docs/P/NoTrace.lean').write_text('copy')
        outs = {s: collect_outputs(t)['modules'] for s, t in trees.items()}
        rows, summary = compute_truth(outs['base'], outs['head'], outs['aa'])
        cls = {r['module']: r['class'] for r in rows}
        check('same source and outputs: outputs-equal', cls.get('P.Same') == 'outputs-equal')
        check('same source, other outputs: known-changed', cls.get('P.Changed') == 'known-changed')
        check('changed source: source-changed', cls.get('P.Edited') == 'source-changed')
        check('head and A/A differ: nondeterministic', cls.get('P.Flaky') == 'nondeterministic')
        check('head only: only-head', cls.get('P.New') == 'only-head')
        check('a generated module under .lake/gen is found by its trace', outs['head']['Gen.G']['source_how'] == 'trace'
              and outs['head']['Gen.G']['source']['path'] == '.lake/gen/Gen/G.lean')
        check('a package module is found in its own package', outs['head']['Q.Dep']['source']['path']
              == '.lake/packages/q/Q/Dep.lean' and cls.get('Q.Dep') == 'outputs-equal')
        check('no trace and one file: found by search', outs['head']['P.NoTrace']['source_how'] == 'search')
        check('no trace and two files: ambiguous, class unknown', outs['base']['P.NoTrace']['source_how'] == 'ambiguous'
              and cls.get('P.NoTrace') == 'unknown')
        check('messages keep info, warning and error entries only',
              outs['head']['P.Same']['outputs']['messages'] == canonical_sha256([['warning', 'w']]))
        check('summary counts', summary['known_changed'] == 1 and summary['nondeterministic'] == 1
              and summary['known_changed_modules'] == ['P.Changed'])
        check('own inputs read from the trace', summary['known_changed_own_inputs'] == {'same': 1, 'changed': 0,
                                                                                         'unknown': 0})
        _, msum = compute_truth(outs['base'], outs['head'], {k: v for k, v in outs['aa'].items() if k != 'P.Changed'})
        check('known-changed split by the A/A build: agreeing, or unknown when the A/A build lacks it',
              summary['known_changed_aa'] == {'agree': 1, 'unknown': 0}
              and msum['known_changed_aa'] == {'agree': 0, 'unknown': 1})

        # the planted difference: one byte of one output of an outputs-equal module
        planted = work / 'planted'
        shutil.copytree(trees['head'], planted, symlinks=True)
        ilean = planted / '.lake/build/lib/lean/P/Same.ilean'
        data = bytearray(ilean.read_bytes())
        data[0] ^= 1
        ilean.write_bytes(bytes(data))
        prow, psum = compute_truth(outs['base'], collect_outputs(planted)['modules'])
        pcls = {r['module']: r for r in prow}
        check('planted ilean byte: P.Same caught as known-changed in kind ilean',
              pcls['P.Same']['class'] == 'known-changed' and pcls['P.Same']['kinds_differ'] == 'ilean')
        check('without A/A: nondeterministic reads UNKNOWN', str(psum['nondeterministic']).startswith(UNKNOWN))

        # records: by extension, then read back
        archive = work / 'records.tar.zst'
        counts = pack_records(trees['head'], archive, ['usage', 'qtrace'])
        check('records packed by extension', counts == {'usage': 8, 'qtrace': 0})
        check('records read back', count_archive(archive) == {'usage': 8})
        empty = work / 'empty.tar.zst'
        pack_records(trees['head'], empty, ['qtrace'])
        check('an empty records archive reads UNKNOWN', str(count_archive(empty)).startswith(UNKNOWN))
        broken = work / 'broken.tar.zst'
        broken.write_bytes(archive.read_bytes()[:40])
        check('an unreadable records archive reads UNKNOWN', str(count_archive(broken)).startswith(UNKNOWN))
        # a tar stream with data after its end marker (a writer's record padding): the reader stops at the marker, and
        # zstd still writes; a reader that closes the pipe then sees zstd die of SIGPIPE
        padded = work / 'padded.tar.zst'
        raw = subprocess.run(['zstd', '-dc', '-q', str(archive)], capture_output=True, check=True).stdout
        subprocess.run(['zstd', '-q', '-c'], input=raw + b'\0' * (4 << 20), stdout=open(padded, 'wb'), check=True)
        check('records read back past trailing padding', count_archive(padded) == {'usage': 8})
        with zstd_members(padded) as members:
            check('members listed past trailing padding', len(list(members)) == 8)
        _, esum = compute_truth({}, outs['head'])
        check('a build with no module: every figure UNKNOWN', str(esum['known_changed']).startswith(UNKNOWN)
              and all(str(v).startswith(UNKNOWN) for v in esum['classes'].values()))

        m1, m2 = manifest(trees['base']), manifest(trees['head'])
        check('manifest differs between different trees', m1['sha256'] != m2['sha256'] and m1['files'] > 0)
        check('manifest is stable', manifest(trees['base']) == m1)

        # the usage store, packed without output blobs
        root = work / 'cache/usage/v1'
        (root / 'cas').mkdir(parents=True)
        (root / 'idx').mkdir()
        (root / 'ctl').mkdir()
        (root / 'ctl/cutoff').write_text('{"enabled":true,"generation":0}')
        def blob(data):
            h = hashlib.sha256(data).hexdigest()
            (root / 'cas' / h).write_bytes(data)
            return h
        tr, co, rd, out, stray = (blob(x) for x in (b'trace', b'contrib', b'reads', b'olean bytes', b'stray'))
        entry = blob(json.dumps({'v': 1, 'module': 'P.M', 'trace': tr, 'contrib': co, 'reads': rd, 'times': None,
                                 'commands': None, 'outputs': {'olean': out, 'ilean': None}}).encode())
        (root / 'idx' / ('ab' * 32)).write_text(json.dumps([entry]))
        store = work / 'store.tar.zst'
        scount = pack_store(root, store)
        names = set()
        with zstd_members(store) as members:
            names = {m for m in members}
        check('the store keeps index, control, entries and the records they name, no output blob',
              names == {f'idx/{"ab" * 32}', 'ctl/cutoff', f'cas/{entry}', f'cas/{tr}', f'cas/{co}', f'cas/{rd}'}
              and scount == {'idx': 1, 'ctl': 1, 'entries': 1, 'record_blobs': 3, 'missing_blobs': 0,
                             'output_blobs_left_out': 1, 'other_blobs_left_out': 1})
        check('no store directory reads UNKNOWN', str(pack_store(work / 'none/usage/v1', work / 's2.tar.zst'))
              .startswith(UNKNOWN))

        # decision records: S1's `verdict`, the older records' terminal `result`
        dec = work / 'decisions.jsonl'
        dec.write_text('\n'.join(json.dumps(r) for r in (
            {'verdict': 'compile'}, {'verdict': 'keep'}, {'kind': 'terminal', 'result': 'compiled'},
            {'kind': 'attempt', 'decision': 'compile'}, {'kind': 'terminal', 'result': 'kept'},
            {'kind': 'terminal', 'result': 'indexRestore'}, {'kind': 'terminal', 'result': 'blocked'})) + '\n')
        check('decisions: keeps (restores too) and compiles of both formats', count_decisions(dec) == {
            'records': 7, 'keep': 3, 'compile': 2, 'other': 2})
        check('no decisions file reads UNKNOWN', str(count_decisions(work / 'none.jsonl')).startswith(UNKNOWN))
    finally:
        shutil.rmtree(work)
    print(f'selftest: {len(failures)} failed' if failures else 'selftest: all passed')
    return 1 if failures else 0


def main(argv):
    commands = {'outputs': cmd_outputs, 'records': cmd_records, 'count': cmd_count, 'manifest': cmd_manifest,
                'store': cmd_store, 'decisions': cmd_decisions, 'truth': cmd_truth, 'selftest': lambda a: selftest()}
    if not argv or argv[0] not in commands:
        print(__doc__, file=sys.stderr)
        return 2
    try:
        return commands[argv[0]](argv[1:])
    except Refusal as e:
        print(f'truth.py: {e}', file=sys.stderr)
        return 2
    except ValueError as e:
        print(f'truth.py: {argv[0]}: bad arguments ({e})', file=sys.stderr)
        return 2


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
