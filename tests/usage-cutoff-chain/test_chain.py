#!/usr/bin/env python3
"""Tests of script/usage-cutoff-chain.py, the chain-measurement harness of LINUX-4034.

No Lean, Lake or network: a phase's build is a stand-in for the run tree's tools/lb.sh that writes decision records,
module times and outputs; the records are the captures under fixtures/ (formats 1 and 3) or hand-written in the shapes
of tests/lake/tests/usageDecideRecords/check.py and src/lake/Lake/Build/UsageDecide.lean (formats 2 and 4).

Run with: python3 tests/usage-cutoff-chain/test_chain.py
"""
import collections
import contextlib
import hashlib
import importlib.util
import io
import json
import math
import os
from pathlib import Path
import random
import re
import shutil
import statistics
import subprocess
import tempfile
import unittest
from unittest import mock
import zipfile

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
FIXTURES = HERE / 'fixtures'
PROJECT = HERE / 'project'
CAPTURE3 = FIXTURES / 'capture-03b4c4ef'
CAPTURE1 = FIXTURES / 'capture-c4a55b6c'
CAPTURE5 = FIXTURES / 'capture-abbbfaf8'

_spec = importlib.util.spec_from_file_location('usage_cutoff_chain', REPO / 'script' / 'usage-cutoff-chain.py')
chain = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(chain)

BASE, HEAD = '1' * 40, '2' * 40
TC = 'e' * 64
TARGETS = ['ChainFix']


def targets_digest(head, base=None):
    text = ' '.join(sorted(head)) + '\n' + ' '.join(sorted(head if base is None else base))
    return hashlib.sha256(text.encode()).hexdigest()[:16]


TARGETS_DIGEST = targets_digest(TARGETS)
MACHINE = {'type': 'c2d-highmem-112', 'cpu_model': 'AMD EPYC 9B14', 'nproc': 112}

# measure.py's figure names at theorem-labs/machcsl-riscv 5c78204a (tools/usage_cutoff/measure.py, `figures` and
# `report`) that the plan's "The report" lists
MEASURE_BEFORE = {'executed_compiles', 'compile_seconds', 'chain_seconds', 'chain_modules'}
MEASURE_AFTER = MEASURE_BEFORE | {'executed_verdicts', 'verdict_seconds'}
MEASURE_CONTROL = {'kept_compared', 'kept_outputs_differ', 'kept_records_differ_only', 'kept_missing_from_a_side',
                   'differ', 'missing'}

SIMP = 'Lean.Meta.simpExtension'
GRIND = 'Lean.Meta.Grind.grindExt'
INSTANCES = 'Lean.Meta.instanceExtension'
CLOSURE_TEXT = ('its import closure changed, or a direct import has no usage record that shows its closure, so a name it '
                'looked up, used or referred to may resolve elsewhere')
# The cause the gate gives a changed closure whose parts it does not record (machcsl-riscv UsageVerdict.lean)
GATE_CLOSURE = 'closure-changed (part not recorded by the gate)'
KEY_SETS = {'keysOff': [], 'defaultOff': ['bodies', 'extradecl', 'importers', 'modnames', 'nsconsts', 'tables']}

# Decision records, in the shapes of tests/lake/tests/usageDecideRecords/check.py (format 4) and of the captures
FACTS = {'binding': 'ok', 'closureChangedFast': 'ok', 'extraOlean': {'error': [], 'ok': []}, 'importOrder': 'ok',
         'kernelDisjoint': 'ok', 'modsys': 'ok', 'recordedClosure': 'ok', 'resolved': 'ok', 'usage': 'ok',
         'views': {'absent': [], 'ok': 1}}
SITE_KEYS = {1: ('rule', 'check', 'module', 'artifact')}
SITE_KEYS[2] = SITE_KEYS[1]
SITE_KEYS[3] = SITE_KEYS[1] + ('extension', 'tree', 'stop', 'cause', 'useKind', 'declaration', 'construct')
SITE_KEYS[4] = SITE_KEYS[3] + ('recorders', 'tables')
SITE_KEYS[5] = SITE_KEYS[4] + ('query', 'key')


def site(rule, version=4, **fields):
    s = dict.fromkeys(SITE_KEYS[version])
    s['rule'] = rule
    for key, value in fields.items():
        if key not in s:
            raise KeyError(f'{key} is no site field of format {version}')
        if key in ('module', 'extension', 'declaration') and isinstance(value, str):
            value = value.split('.')
        elif key == 'construct' and isinstance(value, tuple):
            # kinds as dotted text: an array of name component arrays, as Lake writes it
            value = [kind.split('.') for kind in value]
        s[key] = value
    return s


def simp(cause='not-keyed', version=4):
    return site('read-states', version, extension=SIMP, cause=cause)


def binding(module, version=4):
    return site('binding', version, check='binding', module=module, artifact='local-trace')


def record(kind, module, version, **fields):
    return {'kind': kind, 'module': module.split('.'), 'version': version, **fields}


def attempt(module, decision, at=None, reason=None, ns=1_000_000, version=4):
    fields = dict(candidate={'kind': 'trace'}, decision=decision, facts=FACTS, site=at,
                  reason='a reason' if decision == 'compile' and reason is None else reason)
    if version >= 3:
        fields['verdictNs'] = ns
    return record('attempt', module, version, **fields)


def terminal(module, result, uncovered=None, version=4):
    fields = dict(candidate='trace' if result == 'kept' else None, result=result)
    if version >= 3:
        fields['uncovered'] = {} if uncovered is None else uncovered
    return record('terminal', module, version, **fields)


def no_verdict(module, version=4):
    return record('noVerdict', module, version, reason='it has no trace')


def keep_rejected(module, version=4):
    return record('keepRejected', module, version, candidate={'kind': 'trace'}, by='keepOutputs')


def compiled(module, at, version=4):
    return [attempt(module, 'compile', at, version=version), terminal(module, 'compiled', version=version)]


def kept(module, ns=1_000_000, version=4):
    return [attempt(module, 'keep', ns=ns, version=version), terminal(module, 'kept', version=version)]


def hbverdict(*args, **kwargs):
    """hbcompare's verdict without its `why` (test_a_failing_command_says_why)."""
    return {k: v for k, v in chain.hbcompare(*args, **kwargs).items() if k != 'why'}


def jsonl(records):
    return ''.join(json.dumps(r, sort_keys=True, separators=(',', ':')) + '\n' for r in records)


def times_tsv(rows):
    """`lake-module-times 3` text of {module: (ms, [imports])}, for plain names (no character needs escaping)."""
    names = sorted(rows)
    index = {n: i for i, n in enumerate(names)}
    lines = ['lake-module-times 3']
    for n in names:
        ms, imports = rows[n]
        lines.append(f'{ms}\t{ms}\t{n}\t' + ' '.join(str(index[i]) for i in imports))
    return '\n'.join(lines) + '\n'


def read_times(path):
    """A captured module-times file's plain names, times and imports."""
    rows = [line.split('\t') for line in Path(path).read_text().splitlines()[1:]]
    names = [r[2] for r in rows]
    return {r[2]: (int(r[0]), [names[int(i)] for i in r[3].split()]) for r in rows}


DIGEST_KINDS = ('.olean.server', '.olean.private', '.ir.sig', '.olean', '.ilean', '.ir', '.usepack', '.c')


def capture_outputs(path):
    """outputs.json of a captured `.digests` file: each module's compared outputs, its pack, and no message."""
    out = {}
    for line in Path(path).read_text().splitlines():
        digest, rel = line.split('  ', 1)
        name = rel.rsplit('/', 1)[1]
        kind = next((k for k in DIGEST_KINDS if name.endswith(k)), None)
        if kind is None:
            continue
        module = name[:-len(kind)]
        entry = out.setdefault(module, {'olean': None, 'olean.server': None, 'olean.private': None, 'ilean': None,
                                        'ir': None, 'ir.sig': None, 'c': None, 'messages': [], 'usepack': None})
        entry[kind[1:]] = digest
    return out


def module_outputs(module, **changes):
    out = {kind: f'{module}-{kind}' for kind in ('olean', 'ilean', 'c', 'usepack')}
    out.update({'olean.server': None, 'olean.private': None, 'ir': None, 'ir.sig': None, 'messages': []})
    out.update(changes)
    return out


def pack(usage, usekey=b'{"usekeyVersion":31}', resolved=b'{"resolved":[]}'):
    """A `.usepack` in Lake's frame (src/lake/Lake/Build/UsagePack.lean): header, then the `.usekey`, `.usage` and
    `.resolved` bytes."""
    parts = [usekey, json.dumps(usage).encode(), resolved]
    fields = [f'{k}={len(p)}:{hashlib.md5(p).hexdigest()}' for k, p in zip('kuv', parts)]
    return ('lake-usepack 1 ' + ' '.join(fields) + '\n').encode() + b''.join(parts)


def tar_zst(source, out):
    tar = subprocess.Popen(['tar', '-C', str(source), '-cf', '-', '.'], stdout=subprocess.PIPE)
    subprocess.run(['zstd', '-q', '-f', '-o', str(out)], stdin=tar.stdout, check=True)
    tar.stdout.close()
    if tar.wait() != 0:
        raise RuntimeError('tar failed')
    return out


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def causes_in(path):
    return {line.split('#')[0].strip() for line in Path(path).read_text().splitlines()} - {''}


class Store:
    """A store root of stored phases in the harness's layout: <root>/<run>/<base>-<head>/<toolchain>/<patch>/
    <targets>/<phase>/, the overhead phases under <root>/<run>/<base>-<head>/overhead/<the pair's head toolchain>/
    <targets>/<phase>/."""

    def __init__(self, root, role='implementer'):
        self.root, self.role = Path(root) / role, role

    def dir(self, run, phase, base=BASE, head=HEAD, tc=TC, patch='none', targets=TARGETS_DIGEST, pair=TC):
        top = self.root / run / f'{base}-{head}'
        if phase.startswith('overhead-'):
            return top / 'overhead' / pair / targets / phase
        return top / tc / patch / targets / phase

    def phase(self, run, phase, records=None, times=None, outputs=None, seconds=None, heartbeats=None,
              machine=MACHINE, status='ok', base=BASE, head=HEAD, tc=TC, patch='none', pair=TC, jobs=48, **extra):
        d = self.dir(run, phase, base, head, tc, patch, pair=pair)
        d.mkdir(parents=True)
        if records is not None:
            (d / 'decisions.jsonl').write_text(records if isinstance(records, str) else jsonl(records))
        if times is not None:
            (d / 'module-times.tsv').write_text(times if isinstance(times, str) else times_tsv(times))
        if outputs is not None:
            (d / 'outputs.json').write_text(json.dumps(outputs))
        if seconds is not None:
            (d / 'seconds.json').write_text(json.dumps({'seconds': seconds}))
        if heartbeats is not None:
            (d / 'heartbeats.json').write_text(json.dumps(heartbeats))
        identity = {'role': self.role, 'run': run, 'base': base, 'head': head, 'targets_digest': TARGETS_DIGEST,
                    'toolchain_sha256': tc, 'phase': phase}
        if phase.startswith('overhead-'):
            identity['pair'] = pair
        else:
            identity['patch'] = patch
        if phase != 'seconds' and jobs is not None:
            identity['build_jobs'] = jobs
            extra = {'build_jobs': {'jobs': jobs, 'from': 'cpu.max'}, **extra}
        result = {'identity': identity, 'status': status, 'exit_code': 0 if status == 'ok' else 1,
                  'start': '2026-12-21T00:00:00Z', 'end': '2026-12-21T00:01:00Z', 'machine': machine,
                  'lean_githash': 'cfbdaa8443d1fb9b103c4b7a4aefc4247a8ef840',
                  'toolchain': {'url': 'gs://bucket/tc.tar.zst', 'sha256': tc}, 'targets': TARGETS,
                  'base_targets': TARGETS, **extra}
        (d / 'result.json').write_text(json.dumps(result))
        return d


ARM_EXTRA = {'keys_off': [], 'keys_off_readback': '', 'keys_off_added': []}


def capture_store(store, capture=CAPTURE3, run='R1', phases=('base', 'fresh', 'arm-all'), edit=None,
                  edit_outputs=None, machines=None):
    """The captured phases as stored phases; `edit(phase, records)` and `edit_outputs(phase, outputs)` change what is
    stored."""
    for phase in phases:
        records = [json.loads(line) for line in (capture / f'{phase}.decisions.jsonl').read_text().splitlines()]
        if edit:
            records = edit(phase, records) or records
        outputs = capture_outputs(capture / f'{phase}.digests')
        if edit_outputs:
            edit_outputs(phase, outputs)
        keys = [] if phase == 'arm-all' else phase[len('arm-'):].split('+')
        extra = {'keys_off': keys, 'keys_off_readback': ','.join(keys), 'keys_off_added': []} \
            if phase.startswith('arm-') else {}
        store.phase(run, phase, records=records, times=(capture / f'{phase}.module-times.tsv').read_text(),
                    outputs=outputs, machine=(machines or {}).get(phase, MACHINE), **extra)
    fresh = read_times(capture / 'fresh.module-times.tsv')
    store.phase(run, 'seconds', seconds={m: ms / 1000 for m, (ms, _) in fresh.items()})


GRAPH = {'A': [], 'B': ['A'], 'C': ['A'], 'D': ['B', 'C'], 'E': ['A']}
SECONDS = {'A': 1.0, 'B': 2.0, 'C': 5.0, 'D': 1.0, 'E': 0.5}


def synthetic_run(store, run, arms, seconds=SECONDS, graph=GRAPH, version=4):
    """A run whose arms ({phase: {module: site or 'keep'}}) compile or keep what they name and reuse the rest."""
    times = {m: (round(s * 1000), graph[m]) for m, s in seconds.items()}
    outputs = {m: module_outputs(m) for m in graph}
    base = [r for m in graph for r in (no_verdict(m, version), terminal(m, 'compiled', version=version))]
    store.phase(run, 'base', records=base, times=times, outputs=outputs)
    store.phase(run, 'fresh', records=[terminal(m, 'compiled', version=version) for m in graph], times=times,
                outputs=outputs)
    store.phase(run, 'seconds', seconds=seconds)
    for arm, verdicts in arms.items():
        records = []
        for m in graph:
            verdict = verdicts.get(m)
            if verdict is None:
                records.append(terminal(m, 'traceReuse', version=version))
            elif verdict == 'keep':
                records += kept(m, version=version)
            else:
                records += compiled(m, verdict, version=version)
        keys = [] if arm == 'arm-all' else arm[len('arm-'):].split('+')
        store.phase(run, arm, records=records, times=times, outputs=outputs, keys_off=keys,
                    keys_off_readback=','.join(keys), keys_off_added=[])


class Case(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix='chain-test-')
        self.addCleanup(temp.cleanup)
        self.tmp = Path(temp.name)
        self.store = Store(self.tmp / 'store')
        patcher = mock.patch.object(chain, 'machine_info', lambda: dict(MACHINE))
        patcher.start()
        self.addCleanup(patcher.stop)

    def main(self, *argv):
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            code = chain.main([str(a) for a in argv])
        self.output = out.getvalue()
        return code

    def report(self, *extra, works=None):
        out = self.tmp / 'report.json'
        if out.exists():
            out.unlink()
        code = self.main('report', '--work', *(works or [self.store.root]), '--out', out, *extra)
        return code, (json.loads(out.read_text()) if out.exists() else None)

    def capture_report(self, *extra, **kw):
        store = Store(self.tmp / f'store-{len(list(self.tmp.iterdir()))}')
        capture_store(store, **kw)
        return self.report(*extra, works=[store.root])


class RecordsTest(Case):
    def test_compiled_and_kept_sets_come_from_terminal_records_and_a_keep_rejected_module_counts_as_compiled(self):
        records = [attempt('A', 'keep'), keep_rejected('A'), terminal('A', 'compiled'),
                   *kept('B'),
                   terminal('C', 'traceReuse'),
                   no_verdict('D'), terminal('D', 'compiled'),
                   attempt('E', 'compile', binding('E')), terminal('E', 'compileFailed'),
                   attempt('F', 'keep'), terminal('F', 'otherFailure')]
        phase = chain.read_phase(jsonl(records))
        self.assertEqual(phase.compiled, {'A', 'D', 'E', 'F'})
        self.assertEqual(phase.kept, {'B'})
        self.assertEqual(phase.reused, {'C'})
        self.assertEqual(phase.reasons['A']['rule'], 'keepRejected')
        self.assertEqual((phase.reasons['D']['rule'], phase.reasons['D']['key']), ('noVerdict', None))
        self.assertEqual(phase.reasons['E']['rule'], 'binding')

    def test_a_module_with_two_terminal_records_in_one_phase_exits_2(self):
        for phase in ('base', 'fresh', 'arm-all'):
            with self.subTest(phase=phase):
                def twice(p, records):
                    if p == phase:
                        return records + [next(r for r in records if r['kind'] == 'terminal')]
                code, _ = self.capture_report(edit=twice)
                self.assertEqual(code, 2)
                self.assertIn('terminal records, not exactly one', self.output)

    def test_an_unknown_format_version_kind_or_result_exits_2(self):
        def change(**fields):
            def edit(phase, records):
                if phase == 'arm-all':
                    records[-1].update(fields)
            return edit
        for name, edit in (('version 6', change(version=6)), ('version 0', change(version=0)),
                           ('kind', change(kind='verdict')), ('result', change(result='mystery'))):
            with self.subTest(case=name):
                code, _ = self.capture_report(edit=edit)
                self.assertEqual(code, 2)
                self.assertIn('decision records:10:', self.output)

    def test_a_restore_result_in_any_phase_exits_2(self):
        for result in ('inputHashRestore', 'archiveUnpack', 'serviceHit', 'indexRestore'):
            for phase in ('base', 'fresh', 'arm-all'):
                with self.subTest(result=result, phase=phase):
                    def restore(p, records):
                        if p == phase:
                            for r in records:
                                if r['kind'] == 'terminal' and r['module'] == ['Other']:
                                    r['result'] = result
                    code, _ = self.capture_report(edit=restore)
                    self.assertEqual(code, 2)
                    self.assertIn(f'was restored ({result})', self.output)

    def test_base_records_count_for_uncovered_and_the_overhead_phases_need_no_terminal_records(self):
        times = {'Seed': (1000, []), 'Other': (500, ['Seed'])}

        def overhead(store):
            store.phase('R1', 'overhead-before', times=times, tc='a' * 64)
            store.phase('R1', 'overhead-head', times=times)
        store = Store(self.tmp / 'clean')
        capture_store(store)
        overhead(store)
        code, report = self.report(works=[store.root])
        self.assertEqual(code, 0, self.output)
        self.assertEqual(report['runs']['R1']['uncovered']['base'], {})

        def uncovered(phase, records):
            if phase == 'base':
                next(r for r in records if r['kind'] == 'terminal')['uncovered'] = {'simp-index': 2}
        store = Store(self.tmp / 'uncovered')
        capture_store(store, edit=uncovered)
        overhead(store)
        code, report = self.report(works=[store.root])
        self.assertEqual(code, 1)
        self.assertEqual(report['runs']['R1']['uncovered']['base'], {'simp-index': 2})


class TimesAndChainTest(Case):
    def test_module_times_names_are_decoded_and_imports_follow_line_indices(self):
        text = 'lake-module-times 3\n7\t12\tA.%#3\t1\n5\t5\tA.%-.x%2Ey\t\n'
        self.assertEqual(chain.read_module_times(text), {'A.3': (7, ['A..x.y']), 'A..x.y': (5, [])})
        self.assertEqual(chain.read_module_times((CAPTURE3 / 'fresh.module-times.tsv').read_text()),
                         read_times(CAPTURE3 / 'fresh.module-times.tsv'))
        for bad in ('lake-module-times 2\n', 'lake-module-times 3\n7\t7\tA\t4\n', 'lake-module-times 3\n7\t7\tA%zz\t\n'):
            with self.subTest(text=bad), self.assertRaises(chain.Refusal):
                chain.read_module_times(bad)

    def test_the_chain_of_a_diamond_graph(self):
        imports = {'A': [], 'B': ['A'], 'C': ['A'], 'D': ['B', 'C']}
        self.assertEqual(chain.chain(imports, {'A': 1.0, 'B': 2.0, 'C': 5.0, 'D': 1.0}), (7.0, ['A', 'C', 'D']))
        self.assertEqual(chain.chain(imports, {'A': 1.0, 'B': 2.0, 'C': 0.0, 'D': 1.0}), (4.0, ['A', 'B', 'D']))
        self.assertEqual(chain.chain(imports, {'D': 3.0}), (3.0, ['D']))
        self.assertEqual(chain.chain(imports, {}), (0.0, []))

    def identity_args(self, run):
        return ['--run', run, '--role', 'implementer', '--store', self.store.root, '--base', BASE, '--head', HEAD,
                '--target', 'ChainFix', '--toolchain', 'gs://bucket/tc.tar.zst', '--sha256', TC,
                '--work', self.tmp / 'work']

    def test_the_seconds_table_takes_the_largest_executed_duration_and_the_fresh_time_where_none_executed(self):
        cut = (FIXTURES / 'whatran-50037287061-cut.jsonl').read_text()
        template = json.loads(cut.splitlines()[1])
        self.assertTrue(template['identity'].endswith('(lean Linux.UnitTest.Ctx.PfdCtxStmt)'))

        def row(duration, executor='Re', module='Linux.UnitTest.Ctx.PfdCtxStmt'):
            r = json.loads(json.dumps(template))
            r['identity'] = r['identity'].replace('Linux.UnitTest.Ctx.PfdCtxStmt', module)
            r['duration'], r['reproducer']['executor'] = duration, executor
            return r
        whatran = self.tmp / 'whatran.jsonl'
        whatran.write_text(cut + jsonl([row('2.5s'), row('9.0s', 'Cache'), row('1:01.8s', module='Long.Minute'),
                                        row('1:02:03.5s', module='Long.Hour')]))
        fresh = {'Linux.UnitTest.Ctx.PfdCtxStmt': (1000, []), 'Fresh.Only': (1234, []), 'CheckCommon': (50, [])}
        for run in ('R1', 'R2'):
            self.store.phase(run, 'fresh', records=[terminal(m, 'compiled') for m in fresh], times=fresh, outputs={})
        self.assertEqual(self.main('seconds', *self.identity_args('R1'), '--whatran', whatran), 0, self.output)
        table = json.loads((self.store.dir('R1', 'seconds') / 'seconds.json').read_text())['seconds']
        self.assertEqual(table['Linux.UnitTest.Ctx.PfdCtxStmt'], 2.5)
        self.assertEqual(table['Linux.kernel.smp.SmpcfdPrepareCpu.SpecDraft'], 1.5)
        self.assertAlmostEqual(table['Long.Minute'], 61.8)
        self.assertAlmostEqual(table['Long.Hour'], 3723.5)
        self.assertEqual(table['Fresh.Only'], 1.234)
        self.assertEqual(table['CheckCommon'], 0.05)
        self.assertNotIn('Linux.Model.Draft.ExecCtxInstMetaTestRootForall', table)
        for duration in ('61.8 s', '1:1.8s', '1m1.8s', '1.5'):
            with self.subTest(duration=duration):
                bad = self.tmp / 'bad.jsonl'
                bad.write_text(cut + jsonl([row(duration)]))
                self.assertEqual(self.main('seconds', *self.identity_args('R2'), '--whatran', bad), 2)
                self.assertIn(f'a what-ran duration {duration!r} of no known shape', self.output)


class CauseTableTest(Case):
    def reason(self, at, version=4, text='a reason'):
        return chain.reason_of(attempt('M', 'compile', at, reason=text, version=version))

    def test_each_rule_of_the_head_maps_by_the_cause_table(self):
        source = (REPO / 'src/lake/Lake/Build/UsageDecide.lean').read_text()
        rules = set(re.findall(r'rule := "([^"]+)"', source))
        self.assertTrue(rules)
        self.assertLessEqual(rules, set(chain.CAUSE_TABLE))
        mapped = {
            'read-states': [(simp(), 'simp'), (simp('key-off'), 'simp'), (simp('public-getter'), None),
                            (site('read-states', extension=GRIND, cause='not-keyed'), 'grind'),
                            (site('read-states', extension='Lean.Meta.Grind.liaExt', cause='key-off'), 'grind'),
                            (site('read-states', extension='Lean.Linter.someExtension', cause='not-keyed'), None)]
            + [(site('read-states', extension=ext, cause='not-keyed'), 'simp') for ext in (
                'Lean.Meta.sevalSimpExtension', 'Lean.Meta.Simp.simprocExtension',
                'Lean.Meta.Simp.simprocSEvalExtension', 'Lean.Elab.WF.wfPreprocessSimpExtension',
                'Lean.Elab.Tactic.Omega.bitvec_to_nat', 'Std.Internal.treeTacExt', 'Lean.methodSpecsSimpExtension',
                'Lean.Meta.NormCast.pushCastExt')],
            'read-instances': [(site('read-instances', extension=INSTANCES, cause='not-keyed'), 'inst'),
                               (site('read-instances', extension=INSTANCES, cause='default-instances'), None),
                               (site('read-instances', extension=INSTANCES, cause='key-off'), 'inst'),
                               (site('read-instances', extension=INSTANCES, cause='default-off'), 'inst')],
            # a read by key whose selection or visited nodes changed is no key's; read whole with its key off, its
            # extension's key
            'read-tree': [(site('read-tree', extension=SIMP, tree=3), None),
                          (site('read-tree', extension=SIMP, tree=3, cause='tree-selection'), None),
                          (site('read-tree', extension=GRIND, tree=1, cause='tree-visited'), None),
                          (site('read-tree', extension=INSTANCES, tree=0, cause='tree-unvouched'), None),
                          (site('read-tree', extension=SIMP, tree=3, cause='key-off'), 'simp'),
                          (site('read-tree', extension=SIMP, tree=3, cause='default-off'), 'simp'),
                          (site('read-tree', extension='Lean.Meta.Simp.simprocExtension', tree=0, cause='key-off'),
                           'simp'),
                          (site('read-tree', extension=GRIND, tree=1, cause='key-off'), 'grind'),
                          (site('read-tree', extension=GRIND, tree=1, cause='default-off'), 'grind'),
                          (site('read-tree', extension='Lean.Linter.someExtension', tree=0, cause='key-off'), None)],
            'extra-changed': [(site('extra-changed', module='P', useKind=kind), key) for kind, key in (
                ('declaration', 'extradecl'), ('indirect', 'extradecl'), ('machinery', None),
                ('compiler-code', None), ('declarations', None), (None, None))],
            'used-constant': [(site('used-constant', module='P', declaration='P.f', cause=cause), key)
                              for cause, key in (('used-body', 'bodies'), ('used-body-read', 'bodies'),
                                                 ('used-statement', None), ('used-unfolding', None), (None, None))],
            'closure-changed': [(site('closure-changed', cause=cause), key) for cause, key in (
                ('closure-tables', 'tables'), ('closure-derived', None), ('closure-order', None),
                ('closure-both', None), ('closure-unrecorded', None))],
        }
        for rule in ('read-header', 'read-module-entries', 'read-all', 'resolved-changed'):
            mapped[rule] = [(site(rule, cause='not-keyed', construct=('Lean.Parser.Command.open',)), None)]
        for rule in rules - set(mapped):
            mapped[rule] = [(site(rule), None)]
        for rule, cases in sorted(mapped.items()):
            for at, key in cases:
                with self.subTest(rule=rule, site=at):
                    self.assertEqual(self.reason(at)['key'], key)
                    self.assertEqual(self.reason(at)['rule'], rule)
        # decide writes a read by key with no cause, the part of its digest that changed, or its key off
        with self.assertRaisesRegex(chain.Refusal, "read-tree site with cause 'not-keyed'"):
            self.reason(site('read-tree', extension=SIMP, tree=3, cause='not-keyed'))

    def test_format_5_sites_name_the_query_and_the_key_switched_off(self):
        at = site('read-tree', 5, extension=SIMP, tree=3, module='T.A', cause='tree-selection', query=0, stop=2)
        self.assertIsNone(self.reason(at, version=5)['key'])
        self.assertEqual(self.reason(at, version=5)['provider'], 'T.A')
        off = site('read-tree', 5, extension=GRIND, tree=1, cause='key-off', key='grind')
        self.assertEqual(self.reason(off, version=5)['key'], 'grind')
        chain.check_record(attempt('M', 'compile', at, version=5), 'decision records:1')
        with self.assertRaisesRegex(chain.Refusal, r"a site of format 4 with fields \[.*'query'"):
            chain.check_record(attempt('M', 'compile', at, version=4), 'decision records:1')

    def test_a_site_naming_its_key_read_whole_maps_by_its_part_else_to_that_key(self):
        unlisted = 'Lean.Linter.someExtension'
        for at, key in ((site('read-tree', 5, extension=unlisted, tree=0, cause='key-off', key='simp'), 'simp'),
                        (site('closure-changed', 5, cause='key-off', key='closure-join'), 'closure-join'),
                        (site('closure-changed', 5, cause='default-off', key='closure-join'), 'closure-join'),
                        # a closure part that maps to a key of its own decides; one that maps to none, the named key
                        (site('closure-changed', 5, cause='closure-tables', key='closure-join'), 'tables'),
                        (site('closure-changed', 5, cause='closure-order', key='closure-join'), 'closure-join')):
            with self.subTest(site=at):
                self.assertEqual(self.reason(at, version=5)['key'], key)
        with self.assertRaisesRegex(chain.Refusal, "names the key 'no-such-key', which the harness does not know"):
            self.reason(site('closure-changed', 5, cause='key-off', key='no-such-key'), version=5)
        # a switched-off site that names no key maps as before: by its extension, or not at all
        with self.assertRaisesRegex(chain.Refusal, "closure-changed site with cause 'key-off'"):
            self.reason(site('closure-changed', 5, cause='key-off'), version=5)

    def test_a_construct_maps_to_the_key_whose_list_holds_its_syntax_kinds(self):
        lists = {'modnames': 'MODNAMES_CONSTRUCTS', 'importers': 'IMPORTERS_CONSTRUCTS',
                 'nsconsts': 'NSCONSTS_CONSTRUCTS'}
        for key, constant in lists.items():
            with mock.patch.object(chain, constant, ('Machcsl.listed', 'Machcsl.listed2')):
                for rule in ('read-header', 'read-module-entries', 'read-all', 'resolved-changed'):
                    for construct, want in ((('Machcsl.listed',), key), (('Machcsl.listed', 'Machcsl.listed2'), key),
                                            (('Machcsl.other',), None), (('Machcsl.listed', 'Machcsl.other'), None),
                                            (None, None)):
                        with self.subTest(key=key, rule=rule, construct=construct):
                            at = site(rule, cause='not-keyed', construct=construct)
                            self.assertEqual(self.reason(at)['key'], want)
                    at = site(rule, cause='key-off', construct=('Machcsl.listed',))
                    self.assertEqual(self.reason(at)['key'], key)
                    at = site(rule, cause='module-file-pin', construct=('Machcsl.listed',))
                    self.assertIsNone(self.reason(at)['key'])

    def test_the_listed_kinds_of_the_module_name_keys_and_a_construct_that_is_no_array(self):
        path = 'Firmware.Draft.PathInventory.termPath_inventory%_[_,,]'
        for construct, want in ((('Lean.Elab.Command.openPrivate',), 'modnames'),
                                (('LinuxMmu.SK.Draft.ExecCtxInst.eciAssemble',), 'nsconsts'),
                                ((path,), 'importers'),
                                (('Lean.Parser.Command.open', path), None)):
            with self.subTest(construct=construct):
                at = site('read-header', cause='not-keyed', construct=construct)
                self.assertEqual(self.reason(at)['key'], want)
        # the form before kinds became arrays: one comma-joined string
        with self.assertRaisesRegex(chain.Refusal, 'construct is not an array of kind names'):
            self.reason(site('read-header', cause='not-keyed', construct=f'Lean.Parser.Command.open,{path}'))

    def test_a_failed_recorder_heap_reservation_maps_to_no_key(self):
        # the module whose reservation failed, and an importer whose closure holds it
        failed = site('noskip', module='A', artifact='.usage')
        importer = site('sealed-reads-closure', module='A')
        for at, text in ((failed, 'its usage record is incomplete: recorder heap not reserved: 12'),
                         (importer, 'A, of its closure, has an incomplete usage record (recorder heap not reserved: '
                                    '12), so nothing shows that it read no imported data past the seal')):
            with self.subTest(rule=at['rule']):
                self.assertIsNone(self.reason(at, text=text)['key'])

    def test_format_4_closure_and_used_constant_causes(self):
        tables = site('closure-changed', cause='closure-tables', tables='Lean.Meta.unificationHintExtension')
        self.assertEqual(self.reason(tables)['key'], 'tables')
        self.assertEqual(self.reason(tables)['tables'], 'Lean.Meta.unificationHintExtension')
        derived = site('closure-changed', cause='closure-derived', tables='derivedConsts')
        self.assertIsNone(self.reason(derived)['key'])
        with mock.patch.object(chain, 'DERIVED_BY_NAME', True):
            self.assertEqual(self.reason(derived)['key'], 'tables')
        with self.assertRaises(chain.Refusal):
            self.reason(site('closure-changed', cause='uncomputed'))
        # DR-1's closure site names no part: no key, and no refusal
        self.assertIsNone(self.reason(site('closure-changed', 3), version=3)['key'])
        # A reader that uses the definition only by its statement and one that unfolds it: both body-only changes
        statement = site('used-constant', module='BodySeed', declaration='BodySeed.f', cause='used-body',
                         recorders='kernel')
        unfolds = site('used-constant', module='BodySeed', declaration='BodySeed.f', cause='used-body-read')
        self.assertEqual([self.reason(statement)['key'], self.reason(unfolds)['key']], ['bodies', 'bodies'])
        self.assertEqual(self.reason(statement)['recorders'], 'kernel')

    def test_a_rule_or_cause_the_table_does_not_list_exits_2(self):
        for name, at, why in (('rule', site('no-such-rule', 3), "site rule 'no-such-rule' is not in the cause table"),
                              ('cause', simp('no-such-cause', 3), "cause 'no-such-cause', which the cause table"),
                              ('a closure cause on another rule', simp('closure-tables', 3),
                               "cause 'closure-tables', which the cause table"),
                              ('a field format 3 does not have', simp(version=4), 'a site of format 3 with fields')):
            with self.subTest(case=name):
                def swap(phase, records):
                    if phase == 'arm-all':
                        for r in records:
                            if r['kind'] == 'attempt' and r['module'] == ['Reader']:
                                r['site'] = at
                code, _ = self.capture_report(edit=swap)
                self.assertEqual(code, 2)
                self.assertIn(why, self.output)

    def test_the_table_causes_equal_usage_keys_causes(self):
        fixture = FIXTURES / 'usageKeys.causes'
        self.assertEqual(chain.table_causes(), causes_in(fixture))
        self.assertEqual(self.main('causes-check', fixture), 0, self.output)
        head = REPO / 'tests/lake/tests/usageKeys.causes'
        if head.exists():
            self.assertEqual(self.main('causes-check', head), 0, self.output)
        more = self.tmp / 'more.causes'
        more.write_text(fixture.read_text() + 'used-body-unread     # a cause the table does not list\n')
        self.assertEqual(self.main('causes-check', more), 1)
        fewer = self.tmp / 'fewer.causes'
        fewer.write_text(''.join(line for line in fixture.read_text().splitlines(True) if not line.startswith('key-off')))
        self.assertEqual(self.main('causes-check', fewer), 1)

    def test_a_version_1_site_takes_its_extension_from_the_pinned_reason_text(self):
        phase = chain.read_phase((CAPTURE1 / 'arm-all.decisions.jsonl').read_text())
        reader = phase.reasons['Reader']
        self.assertEqual((reader['rule'], reader['extension'], reader['key']), ('read-states', SIMP, 'simp'))
        self.assertEqual(phase.reasons['Seed']['rule'], 'binding')
        self.assertEqual(phase.compiled, {'Seed', 'SeedMod', 'Reader', 'ReaderMod'})
        self.assertEqual(phase.kept, {'Other'})

    def test_the_pinned_reason_texts_of_usage_decide_c4a55b6c(self):
        texts = {
            'it has no usage key': 'binding', 'its local inputs changed': 'binding',
            'its usage record describes another .olean': 'binding',
            'a module-system file of its closure changed': 'modsys',
            'its usage record is missing or is not the one its key was written from': 'usage-record',
            'it is a module-system file, which the usage cutoff does not keep': 'ineligible',
            'it is precompiled, which the usage cutoff does not keep': 'ineligible',
            'M.X, whose provides changed, declares a kernel constant that it declares itself': 'kernel-duplicate',
            'M.X, whose provides changed, declares a kernel constant that M.Y declares': 'kernel-duplicate',
            'M.X, of its closure, has no current usage record that gives its kernel constants': 'kernel-unread',
            'the kernel constants of M.X, a module-system file of its closure, cannot be read': 'kernel-unread',
            'the kernel constants of the toolchain modules it imports cannot be read': 'kernel-unread',
            'M.X, whose machinery it used, has no current usage record': 'no-current-record',
            'M.X, whose imported data it read, has no current usage record': 'no-current-record',
            'M.X, whose header it read, is no longer in its import closure': 'left-closure',
            'M.X, whose header it read, is neither in its import closure nor in the toolchain': 'unknown-module',
            'M.X, of its closure, can read imported data past the seal (M.X reaches M.Y through `import all`)':
                'seal-breach',
            'M.X, of its closure, can read imported data past the seal (M.X reaches M.Y through an import whose '
            '`import all` flag is unknown)': 'seal-breach',
            CLOSURE_TEXT: 'closure-changed',
            'its usage record may be incomplete': 'noskip',
            'its compile read imported data past the seal (M.Y, M.Z)': 'sealed-reads',
            'a module of its closure had no usage digests when it was compiled': 'uncovered-closure',
            'its usage key does not record M.X, whose machinery it used': 'extra-unrecorded',
            'M.X, whose machinery it used, changed': 'extra-changed',
            "an import's closure changed after a module of its closure was compiled": 'closure-edge',
            'a name it looked up, used or referred to may now resolve to another module': 'resolved-changed',
            'M.X, of its closure, has no current usage record, so nothing shows that it read no imported data past '
            'the seal': 'sealed-reads-closure',
            'M.X, of its closure, read imported data past the seal (M.Y)': 'sealed-reads-closure',
            'M.X, of its closure, has a usage record that may miss a read, so nothing shows that it read no imported '
            'data past the seal': 'sealed-reads-closure',
            'a declaration it read by name, M.f, changed': 'read-by-name',
            'the ordered header of M.X that it read changed': 'read-header',
            f'the {SIMP} entry of M.f that it read changed': 'read-decl-entry',
            f'the {SIMP} entries of M.X that it read changed': 'read-module-entries',
            'the import order of M.X, whose imported data it read, is unavailable': 'closure-order',
            'it read every imported declaration, and a module of its closure changed': 'read-all',
            f'the {SIMP} entries of its closure changed': 'read-states',
            f'the {SIMP} entries of namespace Foo in its closure changed': 'read-scopes',
            'the instances of Foo.Bar in its closure changed': 'read-instances',
            'a constant it used, M.f, changed meaning': 'used-constant',
            'a specialization-cache key it looked up has other providers': 'spec-providers',
            'M.X, of its closure, has no usage key that binds its records to its .olean': 'untrusted-closure-module',
            'the eager read of its fact usage failed': 'eager-unread',
            'the decision did not read its fact binding': 'replay-unread',
            'reading its fact usage failed': 'read-error', 'reading its facts failed': 'read-error',
        }
        for text, rule in texts.items():
            with self.subTest(text=text):
                self.assertEqual(chain.read_reason_text(text)['rule'], rule)
        self.assertEqual(chain.read_reason_text(f'the {SIMP} entries of its closure changed')['extension'], SIMP)
        self.assertEqual(chain.read_reason_text('the instances of Foo.Bar in its closure changed')['extension'],
                         INSTANCES)
        self.assertEqual(chain.read_reason_text('M.X, whose machinery it used, changed')['provider'], 'M.X')
        self.assertIsNone(chain.read_reason_text(CLOSURE_TEXT)['key'])
        with self.assertRaises(chain.Refusal):
            chain.read_reason_text('a reason no release wrote')


HB_NOISE = FIXTURES / 'hb-noise'
# The noise reports of fixtures/hb-noise, each test compiled 3 times a side with -DElab.async=false (simp1 once)
NOISE_TESTS = (('hb-noise-222qb', 'grind_10160'), ('hb-noise3-7h7dl', 'grind_10317'),
               ('hb-noise4-d2f9m', 'grind_10317'), ('hb-noise5-v8dkb', 'grind_10317'))


def hbreport(rows, thrown=0):
    """A `.hbreport`: its header with `thrown`, then each row (position, command, used[, budget, thrown])."""
    out = f'# heartbeat-report v1 module=M thrown={thrown} kernel_thrown=0\n'
    for position, command, used, *rest in rows:
        budget, row_thrown = rest or (200000, 0)
        out += f'{position}\t{command}\t{used}\t{budget}\t{row_thrown}\n'
    return out


def command_reports(commands, compiles):
    """One report per compile of a module whose commands ([(name, [used per compile])]) each start a line."""
    return [hbreport([(f'{line}:0', name, used[i]) for line, (name, used) in enumerate(commands, 1)])
            for i in range(compiles)]


def synthetic_record(module, commands, body_reads=False):
    """The record of a module whose commands are [(name, [used without recording], [used with it])]."""
    compiles = len(commands[0][1])
    return chain.hb_record(module, command_reports([(n, off) for n, off, _ in commands], compiles),
                           command_reports([(n, on) for n, _, on in commands], compiles), body_reads)


def noise_reports(job, test, side):
    """The fixture's reports of one noise Job's test on one side (`off` or `on`), in compile order."""
    return [p.read_text() for p in sorted((HB_NOISE / job / test).glob(f'{side}*.hbreport'))]


def noise_record(job, test, compiles=6):
    """The record of a noise Job's test over `compiles` compiles a side: its reports in order, repeated where there
    are fewer, which keeps each command's median and spread (six by default, the schedule's first count)."""
    sides = {side: noise_reports(job, test, side) for side in ('off', 'on')}
    return chain.hb_record(f'{job}/{test}', *([reports[i % len(reports)] for i in range(compiles)]
                                               for reports in sides.values()), False)


def renamed(record, module):
    """A module record under another module name, as a second file of the same rows."""
    return {**record, 'module': module, 'commands': [{**c, 'module': module} for c in record['commands']]}


def balanced_records(count=10):
    """`count` files of one noisy command each, d +1 and -1 by turns, each within its bound (twice its spread of 2)."""
    return [synthetic_record(f'Balanced{i}', [('c', [100, 102, 101] * 2, [102, 101, 102] * 2 if i % 2 == 0 else
                                               [100, 101, 100] * 2)]) for i in range(count)]


# tests/elab/heartbeatReportProbe.lean's rows: a probe per kind of read and per read site (its site rule and lookup),
# each with its control (one more heartbeat with recording on), and LINUX-2693's control
PROBES = [('hbprobe.kind.simp', [100], [100]), ('hbprobe.control.hbprobe.kind.simp', [100], [101]),
          ('hbprobe.kind.grind', [200], [200]), ('hbprobe.control.hbprobe.kind.grind', [200], [201]),
          ('hbprobe.kind.inst', [300], [300]), ('hbprobe.control.hbprobe.kind.inst', [300], [301]),
          ('hbprobe.site.«read-states».simp', [400], [400]),
          ('hbprobe.control.hbprobe.site.read-states.«simp»', [400], [401]),
          ('hbprobe.control.base', [50], [51])]
FORK_COMMIT = '4' * 40
TOOLCHAIN_SHA = 'a' * 64


def probe_record(commands=PROBES, body_reads=False):
    return synthetic_record('heartbeatReportProbe', commands, body_reads)


def replaced(commands, name, without, with_usage):
    return [(name, without, with_usage) if c[0] == name else c for c in commands]


def hb_half(*records, commit=FORK_COMMIT, sha=TOOLCHAIN_SHA):
    """The stored values of one half of c-heartbeats (forkhb's heartbeats.json)."""
    return {'format': chain.HB_FORMAT, 'fork_commit': commit, 'toolchain_sha256': sha, 'values': list(records)}


def forced(record, compiles=None, failure=chain.HB_RESERVATION_FAILURE):
    """A record of the forced reservation failure: each compile with recording names `failure`."""
    return {**record, 'recorder_heap_failure': [failure] * (compiles or record['compiles'])}


def forced_half(built=None, fallback=None, compile_heap=None, pre_fix=None):
    """forkhb's `forced` block: by default the probe test and a grind test equal with recording on and off, and in
    the fallback half, the compile-heap plant's and the pre-fix recorder's the probe's rows 3 heartbeats more with
    recording through twelve compiles."""
    equal = probe_record([(name, off, off) for name, off, _ in PROBES])
    grind = synthetic_record('grind_10317', [('c', [100, 102, 101] * 2, [101, 102, 100] * 2)])
    shared = probe_record([(name, off * 12, [v + 3 for v in off * 12]) for name, off, _ in PROBES])
    return {'built': built if built is not None else [forced(equal), forced(grind)],
            'fallback': fallback if fallback is not None else [forced(shared)],
            'compile_heap': compile_heap if compile_heap is not None else [forced(shared, failure=None)],
            'pre_fix': pre_fix if pre_fix is not None else [forced(shared)]}


def hb_stored(*records, commit=FORK_COMMIT, sha=TOOLCHAIN_SHA):
    """A harness heartbeats.json of the records."""
    return {**hb_half(*records, commit=commit, sha=sha), 'asked': '200', 'modules': [r['module'] for r in records],
            'added': [], 'extended': [], 'fork_nonzero': 0}


class ReportTest(Case):
    def test_the_figures_of_the_captured_dr1_records(self):
        code, report = self.capture_report()
        self.assertEqual(code, 0, self.output)
        run = report['runs']['R1']
        self.assertEqual(run['before'], {'executed_compiles': 5, 'compile_seconds': 1.761, 'chain_seconds': 0.682,
                                         'chain_modules': 2})
        arm = run['arms']['arm-all']
        self.assertEqual(arm['after'], {'executed_compiles': 4, 'compile_seconds': 1.361, 'executed_verdicts': 3,
                                        'verdict_seconds': 0.231, 'chain_seconds': 0.682, 'chain_modules': 2})
        self.assertEqual(arm['chain'], ['SeedMod', 'ReaderMod'])
        self.assertEqual(arm['compiled'], ['Reader', 'ReaderMod', 'Seed', 'SeedMod'])
        self.assertEqual(arm['kept'], ['Other'])
        self.assertEqual(arm['uncovered'], {})
        self.assertEqual(run['machine'], {'type': MACHINE['type'], 'cpu_model': MACHINE['cpu_model']})
        self.assertEqual((run['base'], run['head'], run['toolchain']['sha256'], run['patch']), (BASE, HEAD, TC, 'none'))

    def test_the_report_names_its_figures_as_measure_py_does_at_5c78204a(self):
        _, report = self.capture_report()
        run = report['runs']['R1']
        self.assertEqual(set(run['before']), MEASURE_BEFORE)
        self.assertEqual(set(run['arms']['arm-all']['after']), MEASURE_AFTER)
        self.assertEqual(set(run['arms']['arm-all']['control']), MEASURE_CONTROL)

    def test_a_kept_module_weighs_nothing_and_a_compiled_one_its_table_seconds_in_every_arm(self):
        synthetic_run(self.store, 'R1', {
            'arm-all': {'A': binding('A'), 'B': 'keep', 'C': 'keep', 'D': 'keep', 'E': 'keep'},
            'arm-simp': {'A': binding('A'), 'B': 'keep', 'C': simp('key-off'), 'D': 'keep', 'E': 'keep'}})
        records = [json.loads(line) for line in (self.store.dir('R1', 'arm-all') / 'decisions.jsonl').read_text()
                   .splitlines()]
        next(r for r in records if r['kind'] == 'attempt' and r['module'] == ['C'])['verdictNs'] = 10 ** 12
        (self.store.dir('R1', 'arm-all') / 'decisions.jsonl').write_text(jsonl(records))
        code, report = self.report()
        self.assertEqual(code, 0, self.output)
        arms = report['runs']['R1']['arms']
        self.assertEqual(arms['arm-all']['after']['compile_seconds'], 1.0)
        self.assertEqual(arms['arm-all']['after']['chain_seconds'], 1.0)
        self.assertEqual(arms['arm-all']['after']['verdict_seconds'], 1000.004)
        self.assertEqual(arms['arm-simp']['after']['compile_seconds'], 6.0)
        self.assertEqual(arms['arm-simp']['after']['chain_seconds'], 6.0)
        self.assertEqual(arms['arm-simp']['chain'], ['A', 'C'])
        self.assertEqual(report['runs']['R1']['before'], {'executed_compiles': 5, 'compile_seconds': 9.5,
                                                          'chain_seconds': 7.0, 'chain_modules': 3})

    def test_report_exits_2_on_phases_of_different_identities(self):
        capture_store(self.store)
        self.store.phase('R1', 'arm-simp', records=[], times={}, outputs={}, tc='f' * 64, **ARM_EXTRA)
        self.assertEqual(self.report()[0], 2)
        self.assertIn('disagree on their identity', self.output)
        other = Store(self.tmp / 'other')
        capture_store(other)
        other.phase('R1', 'overhead-head', times={'Seed': (1, [])}, head='3' * 40)
        self.assertEqual(self.report(works=[other.root])[0], 2)
        self.assertIn('disagree on their identity', self.output)
        role = Store(self.tmp / 'roles', role='tester')
        capture_store(role)
        self.assertEqual(self.report(works=[self.store.root, role.root])[0], 2)

    def test_a_failed_phase_exits_2(self):
        capture_store(self.store, phases=('base', 'fresh'))
        self.store.phase('R1', 'arm-all', records=[], times={}, outputs={}, status='failed', **ARM_EXTRA)
        self.assertEqual(self.report()[0], 2)
        self.assertIn('arm-all did not succeed', self.output)

    def test_reasons_group_by_site_rule_then_extension_and_cause(self):
        synthetic_run(self.store, 'R1', {'arm-all': {
            'A': binding('A'), 'B': simp(), 'C': simp(), 'D': site('read-states', extension=GRIND, cause='not-keyed'),
            'E': 'keep'}})
        code, report = self.report()
        self.assertEqual(code, 0, self.output)
        arm = report['runs']['R1']['arms']['arm-all']
        rows = {(r['rule'], r['extension'], r['provider'], r['cause'], r['key']):
                (r['modules'], r['seconds'], r['chain_modules'], r['chain_seconds']) for r in arm['reasons']}
        self.assertEqual(rows, {('binding', None, 'A', None, None): (1, 1.0, 1, 1.0),
                                ('read-states', SIMP, None, 'not-keyed', 'simp'): (2, 7.0, 1, 5.0),
                                ('read-states', GRIND, None, 'not-keyed', 'grind'): (1, 1.0, 1, 1.0)})
        self.assertEqual(arm['keys']['simp'], {'modules': 2, 'seconds': 7.0, 'chain_modules': 1,
                                               'chain_seconds': 5.0})

    def test_plant_stale_makes_the_control_fail_on_a_copy(self):
        capture_store(self.store)
        self.assertEqual(self.report()[0], 0, self.output)
        code, report = self.report('--plant-stale')
        self.assertEqual(code, 1)
        planted = report['runs']['R1']['planted']
        self.assertEqual(planted['module'], 'Seed')
        control = report['runs']['R1']['arms'][planted['arm']]['control']
        self.assertEqual([d['module'] for d in control['differ']], ['Seed'])
        self.assertEqual(self.report()[0], 0)
        deep = self.store.dir('R1', 'base').parent
        code, report = self.report('--plant-stale', works=[deep])
        self.assertEqual((code, report['runs']['R1']['planted']['module']), (1, 'Seed'), self.output)

    def test_a_kept_module_missing_from_fresh_exits_1(self):
        def drop(phase, outputs):
            if phase == 'fresh':
                del outputs['Other']
        code, report = self.capture_report(edit_outputs=drop)
        self.assertEqual(code, 1)
        control = report['runs']['R1']['arms']['arm-all']['control']
        self.assertEqual((control['kept_missing_from_a_side'], control['missing']), (1, ['Other']))

    def test_a_non_empty_uncovered_exits_1(self):
        for phase in ('fresh', 'arm-all'):
            with self.subTest(phase=phase):
                def uncovered(p, records):
                    if p == phase:
                        next(r for r in records if r['kind'] == 'terminal')['uncovered'] = {'grind-index': 1}
                code, report = self.capture_report(edit=uncovered)
                self.assertEqual(code, 1)

    def test_a_kept_module_differing_only_in_its_records_is_counted_apart(self):
        code, report = self.capture_report()
        self.assertEqual(code, 0)
        control = report['runs']['R1']['arms']['arm-all']['control']
        self.assertEqual(control, {'kept_compared': 1, 'kept_outputs_differ': 0, 'kept_records_differ_only': 1,
                                   'kept_missing_from_a_side': 0, 'differ': [], 'missing': []})

    def test_a_kept_module_whose_only_difference_is_a_warning_line_exits_1(self):
        def warn(phase, outputs):
            if phase == 'arm-all':
                outputs['Other']['messages'] = [['warning', 'unused variable `x`']]
        code, report = self.capture_report(edit_outputs=warn)
        self.assertEqual(code, 1)
        differ = report['runs']['R1']['arms']['arm-all']['control']['differ']
        self.assertEqual([(d['module'], d['kinds']) for d in differ], [('Other', ['messages'])])

    def test_unknown_reads_exit_3(self):
        cases = {
            'a missing fresh': dict(phases=('base', 'arm-all')),
            'an absent uncovered': dict(capture=CAPTURE1),
            'differing machine types': dict(machines={'arm-all': {**MACHINE, 'type': 'n2-standard-64'}}),
            'differing cpu models': dict(machines={'base': {**MACHINE, 'cpu_model': 'Intel Xeon'}}),
        }
        for name, kw in cases.items():
            with self.subTest(case=name):
                code, report = self.capture_report(**kw)
                self.assertEqual(code, 3, self.output)
                self.assertTrue(report['unknown'])
        _, report = self.capture_report(capture=CAPTURE1)
        self.assertEqual(report['runs']['R1']['arms']['arm-all']['uncovered'], 'UNKNOWN')
        self.assertEqual(report['runs']['R1']['arms']['arm-all']['after']['verdict_seconds'], 'UNKNOWN')
        self.assertEqual(report['runs']['R1']['arms']['arm-all']['kept'], ['Other'])
        _, report = self.capture_report(machines={'arm-all': {**MACHINE, 'type': 'n2-standard-64'}})
        self.assertEqual(report['runs']['R1']['machine'], 'UNKNOWN')
        _, report = self.capture_report(phases=('base', 'arm-all'))
        self.assertIn('fresh', report['runs']['R1']['missing_phases'])

    def test_the_overhead_ratio(self):
        capture_store(self.store)
        self.store.phase('R1', 'overhead-before', times={'Seed': (600, []), 'Other': (400, ['Seed'])}, tc='a' * 64)
        self.store.phase('R1', 'overhead-head', times={'Seed': (640, []), 'Other': (400, ['Seed'])})
        code, report = self.report('--before-stand-in', "LINUX-2693's speed release")
        self.assertEqual(code, 0, self.output)
        self.assertEqual(report['runs']['R1']['overhead'], {
            'before_seconds': 1.0, 'head_seconds': 1.04, 'ratio': 1.04, 'within_1_05': True, 'build_jobs': 48,
            'before_toolchain': {'url': 'gs://bucket/tc.tar.zst', 'sha256': 'a' * 64,
                                 'stand_in_for': "LINUX-2693's speed release"}})
        # an overhead-before built as the pair of another head toolchain
        other = Store(self.tmp / 'other')
        capture_store(other)
        other.phase('R1', 'overhead-before', times={'Seed': (600, [])}, tc='a' * 64, pair='b' * 64)
        other.phase('R1', 'overhead-head', times={'Seed': (640, [])})
        code, report = self.report(works=[other.root])
        self.assertEqual((code, report['runs']['R1']['overhead']), (3, 'UNKNOWN'), self.output)
        self.assertIn('R1: overhead-before was not built as the pair of this overhead-head', report['unknown'])
        # a before side stored at 64 commands at once beside a head at 48, or one that recorded no count
        for jobs in (64, None):
            with self.subTest(before_jobs=jobs):
                store = Store(self.tmp / f'jobs-{jobs}')
                capture_store(store)
                store.phase('R1', 'overhead-before', times={'Seed': (600, [])}, tc='a' * 64, jobs=jobs)
                store.phase('R1', 'overhead-head', times={'Seed': (640, [])})
                code, report = self.report(works=[store.root])
                self.assertEqual((code, report['runs']['R1']['overhead']), (3, 'UNKNOWN'), self.output)
                self.assertIn(f'R1: the overhead pair ran Lake with {jobs} and 48 commands at once, not one recorded '
                              'count', report['unknown'])

    def test_a_run_whose_phases_ran_lake_at_two_job_counts_is_unknown(self):
        capture_store(self.store)
        arm = self.store.dir('R1', 'arm-all') / 'result.json'
        result = json.loads(arm.read_text())
        result['build_jobs']['jobs'] = 64
        arm.write_text(json.dumps(result))
        code, report = self.report()
        self.assertEqual(code, 3, self.output)
        self.assertEqual(report['runs']['R1']['build_jobs'], {'base': 48, 'fresh': 48, 'arm-all': 64})
        self.assertTrue(any(u.startswith('R1: its phases ran Lake with') for u in report['unknown']), report['unknown'])

    def heartbeat_store(self, heartbeats, store=None):
        """The captured run with its fresh phase stored as `fresh-hb200`, holding `heartbeats` as heartbeats.json."""
        self.store = store or self.store
        capture_store(self.store)
        fresh = self.store.dir('R1', 'fresh')
        hb = self.store.dir('R1', 'fresh-hb200')
        shutil.move(str(fresh), str(hb))
        result = json.loads((hb / 'result.json').read_text())
        result['identity']['phase'] = 'fresh-hb200'
        result['heartbeats_asked'] = '200'
        (hb / 'result.json').write_text(json.dumps(result))
        if heartbeats is not None:
            (hb / 'heartbeats.json').write_text(json.dumps(heartbeats))

    def test_a_differing_heartbeat_row_with_and_without_a_release_note_exception(self):
        reader = synthetic_record('Reader', [('reader_add_zero', [10] * 12, [11] * 12)])
        self.heartbeat_store(hb_stored(reader, *balanced_records()))
        code, report = self.report('--heartbeats', 'R1=200')
        self.assertEqual(code, 1, self.output)
        self.assertEqual([(r['command'], r['exception']) for r in report['runs']['R1']['heartbeats']['differ']],
                         [('reader_add_zero', None)])
        exceptions = self.tmp / 'exceptions.json'
        exceptions.write_text(json.dumps({'heartbeats': [
            {'module': 'Reader', 'command': 'reader_add_zero', 'exception': 'the heartbeat probe control'}]}))
        code, report = self.report('--heartbeats', 'R1=200', '--exceptions', exceptions)
        self.assertEqual(code, 0, self.output)
        self.assertEqual([r['exception'] for r in report['runs']['R1']['heartbeats']['differ']],
                         ['the heartbeat probe control'])

    def test_the_report_judges_its_run_alone_and_leaves_coverage_to_hbcheck(self):
        self.heartbeat_store(hb_stored(*balanced_records()))
        code, report = self.report('--heartbeats', 'R1=200')
        self.assertEqual(code, 0, self.output)
        hb = report['runs']['R1']['heartbeats']
        self.assertEqual({k: hb['sign_test'][k] for k in ('noisy', 'files', 'n', 'k', 'p', 'result')},
                         {'noisy': 10, 'files': 10, 'n': 10, 'k': 5, 'p': 638 / 1024, 'result': 'pass'})
        self.assertEqual(sorted(r['d'] for r in hb['noisy']), [-1] * 5 + [1] * 5)
        self.assertEqual({name: plant['result'] for name, plant in hb['plants'].items()},
                         {'bound': 'caught', 'five_of_six': 'caught', 'two_values': 'caught', 'sign_test': 'caught'})
        self.assertNotIn('coverage', hb)
        # a run judged alone gives the run-wide figures without judging them: hbcheck judges them over both halves
        self.heartbeat_store(hb_stored(*balanced_records(9)), Store(self.tmp / 'nine'))
        code, report = self.report('--heartbeats', 'R1=200')
        self.assertEqual(code, 0, self.output)
        self.assertEqual(report['runs']['R1']['heartbeats']['sign_test']['result'], 'UNKNOWN')
        self.assertFalse(any('fewer than' in line for line in report['unknown']), report['unknown'])

    def test_unknown_when_heartbeats_were_asked_for_and_none_are_stored(self):
        capture_store(self.store)
        code, report = self.report('--heartbeats', 'R1=200')
        self.assertEqual(code, 3)
        self.assertIn('fresh-hb200', report['runs']['R1']['missing_phases'])
        for name, stored in (('none', None), ('older', {'asked': '200', 'modules': ['Reader'], 'differ': []})):
            with self.subTest(stored=name):
                self.heartbeat_store(stored, Store(self.tmp / name))
                code, report = self.report('--heartbeats', 'R1=200')
                self.assertEqual(code, 3, self.output)
                self.assertEqual(report['runs']['R1']['heartbeats'], 'UNKNOWN')


def serving_arms(serves, key_reason):
    """A run's all-keys arm (A compiled, the rest kept) and the key's arm, whose chain A then C names the key (when it
    serves) or a closure-order read (when it does not)."""
    other = site('closure-changed', cause='closure-order')
    return {'A': binding('A'), 'B': 'keep', 'C': key_reason if serves else other, 'D': 'keep', 'E': 'keep'}


ALL_KEPT = {'A': binding('A'), 'B': 'keep', 'C': 'keep', 'D': 'keep', 'E': 'keep'}
GRIND_SITE = site('read-states', extension=GRIND, cause='key-off')
BODIES_SITE = site('used-constant', module='A', declaration='A.f', cause='used-body', recorders='kernel')


class GainTest(Case):
    def test_closure_join_serves_from_its_own_arm_where_a_site_names_it_switched_off(self):
        join = site('closure-changed', 5, cause='key-off', key='closure-join')
        for serves in (True, False):
            with self.subTest(serves=serves):
                store = Store(self.tmp / f'join-{serves}')
                synthetic_run(store, 'R1', {'arm-all': ALL_KEPT, 'arm-closure-join': serving_arms(serves, join)},
                              version=5)
                code, report = self.report(works=[store.root])
                self.assertEqual(code, 0, self.output)
                self.assertEqual(report['runs']['R1']['serves'], {'closure-join': serves})

    def test_serves_from_the_keys_own_arm_and_built_from_the_all_keys_arm(self):
        synthetic_run(self.store, 'R1', {
            'arm-all': {**ALL_KEPT, 'C': site('read-instances', extension=INSTANCES, cause='not-keyed')},
            'arm-simp': {**ALL_KEPT, 'C': simp('key-off')},
            'arm-grind': {**ALL_KEPT, 'C': simp('not-keyed')}})
        code, report = self.report()
        self.assertEqual(code, 0, self.output)
        run = report['runs']['R1']
        self.assertEqual(run['serves'], {'simp': True, 'grind': False})
        self.assertTrue(run['built']['inst'])
        self.assertFalse(run['built']['simp'])
        self.assertFalse(run['built']['grind'])

    def test_built_reads_each_key_the_reading_measures_on_the_arm_with_all_of_them_read_whole(self):
        synthetic_run(self.store, 'R1', {
            'arm-all': {**ALL_KEPT, 'C': site('read-instances', extension=INSTANCES, cause='not-keyed')},
            'arm-grind+simp': {**ALL_KEPT, 'C': simp('key-off')}})
        code, report = self.report('--read-whole', 'simp,grind')
        self.assertEqual(code, 0, self.output)
        run = report['runs']['R1']
        self.assertEqual({k: (run['built'][k], run['built_from'][k]) for k in ('simp', 'grind', 'inst')},
                         {'simp': (True, 'arm-grind+simp'), 'grind': (False, 'arm-grind+simp'),
                          'inst': (True, 'arm-all')})
        # with none named, every key is read on the all-keys arm
        code, report = self.report()
        self.assertEqual((report['runs']['R1']['built']['simp'], report['runs']['R1']['built_from']['simp']),
                         (False, 'arm-all'))
        # keys whose read-whole arm the run lacks
        code, report = self.report('--read-whole', 'simp,inst')
        self.assertEqual(code, 3, self.output)
        self.assertEqual((report['runs']['R1']['built']['simp'], report['runs']['R1']['built']['grind']),
                         ('UNKNOWN', False))

    def test_the_keyed_capture_serves_simp_on_reader_from_the_arm_with_simp_read_whole(self):
        # the first keyed head: with every key Reader and ReaderMod are kept; with simp read whole they compile
        code, report = self.capture_report(capture=CAPTURE5, phases=('base', 'fresh', 'arm-all', 'arm-simp'))
        self.assertEqual(code, 0, self.output)
        run = report['runs']['R1']
        self.assertEqual(run['serves'], {'simp': True})
        arms = run['arms']
        self.assertIn('Reader', arms['arm-all']['kept'])
        self.assertTrue({'Reader', 'ReaderMod'} <= set(arms['arm-simp']['compiled']))
        rows = {(r['rule'], r['extension'], r['cause'], r['key']) for r in arms['arm-simp']['reasons']}
        self.assertIn(('read-tree', SIMP, 'key-off', 'simp'), rows)

    def test_the_gain_line_lists_the_key_arms_chain_modules_that_the_all_keys_arm_keeps(self):
        synthetic_run(self.store, 'R1', {
            'arm-all': ALL_KEPT,
            'arm-simp': {**ALL_KEPT, 'C': simp('key-off'), 'D': simp('key-off')}})
        code, report = self.report()
        self.assertEqual(code, 0, self.output)
        simp_key = report['keys']['simp']
        self.assertEqual(simp_key['runs']['R1']['shortening'], 6.0)
        self.assertEqual(simp_key['runs']['R1']['kept_by_all'], ['C', 'D'])
        self.assertEqual((simp_key['deciding_runs'], simp_key['gain'], simp_key['pass']), (['R1'], 6.0, True))

    def test_a_run_where_the_all_keys_arm_is_longer_by_any_amount_fails_the_key(self):
        synthetic_run(self.store, 'R1', {'arm-all': ALL_KEPT, 'arm-simp': {**ALL_KEPT, 'C': simp('key-off')}})
        synthetic_run(self.store, 'R2', {'arm-all': {**ALL_KEPT, 'E': binding('E')}, 'arm-simp': ALL_KEPT},
                      seconds={**SECONDS, 'E': 0.001})
        code, report = self.report()
        self.assertEqual(code, 0, self.output)
        simp_key = report['keys']['simp']
        self.assertTrue(simp_key['runs']['R2']['longer'])
        self.assertEqual(simp_key['gain'], 5.0)
        self.assertFalse(simp_key['pass'])

    def test_a_run_whose_two_arms_compile_the_same_modules_stays_out_of_the_summed_gain(self):
        synthetic_run(self.store, 'R1', {'arm-all': ALL_KEPT, 'arm-simp': {**ALL_KEPT, 'C': simp('key-off')}})
        synthetic_run(self.store, 'R2', {'arm-all': {**ALL_KEPT, 'C': site('closure-changed', cause='closure-order')},
                                         'arm-simp': {**ALL_KEPT, 'C': simp('key-off')}})
        code, report = self.report()
        self.assertEqual(code, 0, self.output)
        simp_key = report['keys']['simp']
        self.assertEqual(simp_key['deciding_runs'], ['R1', 'R2'])
        self.assertTrue(simp_key['runs']['R2']['same_modules'])
        self.assertEqual(simp_key['runs']['R2']['shortening'], 0.0)
        self.assertEqual((simp_key['summed_runs'], simp_key['gain'], simp_key['pass']), (['R1'], 5.0, True))

    def test_deciding_runs_over_several_runs_stored_files(self):
        serving = {'simp': {'P1', 'M1'}, 'grind': {'Q1', 'M1'}, 'bodies': {'P2', 'Q1', 'M1'}}
        reasons = {'simp': simp('key-off'), 'grind': GRIND_SITE, 'bodies': BODIES_SITE}
        for run in ('P1', 'P2', 'Q1', 'M1'):
            arms = {'arm-all': ALL_KEPT}
            for key, runs in serving.items():
                arms[f'arm-{key}'] = serving_arms(run in runs, reasons[key])
            synthetic_run(self.store, run, arms)
        code, report = self.report('--pr-runs', 'P1,P2', '--push-runs', 'Q1', '--mq-runs', 'M1',
                                   '--second-round', 'bodies')
        self.assertEqual(code, 0, self.output)
        keys = report['keys']
        self.assertEqual((keys['simp']['deciding_runs'], keys['simp']['gain']), (['P1'], 5.0))
        self.assertEqual((keys['grind']['deciding_runs'], keys['grind']['gain']), (['M1'], 5.0))
        self.assertEqual((keys['bodies']['deciding_runs'], keys['bodies']['gain']), (['P2', 'Q1'], 10.0))
        self.assertEqual(report['runs']['P2']['serves'], {'simp': False, 'grind': False, 'bodies': True})

    def test_a_key_measured_on_one_run_and_missing_on_another_reads_unknown(self):
        synthetic_run(self.store, 'R1', {'arm-all': ALL_KEPT, 'arm-simp': {**ALL_KEPT, 'C': simp('key-off')}})
        synthetic_run(self.store, 'R2', {'arm-all': ALL_KEPT})
        code, report = self.report()
        self.assertEqual(code, 3)
        self.assertEqual(report['keys']['simp']['pass'], 'UNKNOWN')


class FakeLake:
    """Stands in for the run tree's tools/lb.sh: over an empty `.lake` it compiles Seed, Reader and Other of the fixture
    project (each output holds its source's bytes); over a restored base with the cutoff keeping, it keeps Other and
    compiles the rest, Reader at the simp set's whole read."""
    MODULES = {'Seed': [], 'Reader': ['Seed'], 'Other': ['Seed']}

    def __init__(self):
        self.calls = []

    def __call__(self, tree, targets, env, log):
        tree = Path(tree)
        self.calls.append({'targets': list(targets), 'env': dict(env)})
        lib = tree / '.lake/build/lib/lean'
        restored = (lib / 'Other.olean').exists()
        keep = env.get('LAKE_USAGE_CUTOFF_KEEP') != 'false'
        keys_off = [k for k in env.get('LAKE_USAGE_KEYS_OFF', '').split(',') if k]
        (tree / '.lake/build/ir').mkdir(parents=True, exist_ok=True)
        lib.mkdir(parents=True, exist_ok=True)
        records = []
        for m in self.MODULES:
            if restored and keep and m == 'Other':
                records += kept(m)
                continue
            source = (tree / f'{m}.lean').read_bytes()
            for ext in ('olean', 'ilean'):
                (lib / f'{m}.{ext}').write_bytes(source)
            (tree / f'.lake/build/ir/{m}.c').write_bytes(source)
            (lib / f'{m}.trace').write_text(json.dumps({'depHash': '1', 'log': [
                {'level': 'trace', 'message': f'lean {m}.lean'}, {'level': 'info', 'message': f'{m}: ok'}]}))
            (lib / f'{m}.usepack').write_bytes(pack({'keyedQueries': [], 'keep': keep}))
            if restored and keep:
                records += compiled(m, binding(m) if m == 'Seed' else simp('key-off' if 'simp' in keys_off
                                                                              else 'not-keyed'))
            else:
                records += [no_verdict(m), terminal(m, 'compiled')]
        (tree / '.lake/module-times.tsv').write_text(times_tsv({m: (100, i) for m, i in self.MODULES.items()}))
        if env.get('LAKE_USAGE_DECISIONS'):
            with open(env['LAKE_USAGE_DECISIONS'], 'a') as f:
                f.write(jsonl(records))
        Path(log).write_text('built\n')
        return 0


class PhaseTest(Case):
    def setUp(self):
        super().setUp()
        # the layout of the named-test Job's stage1 tarball, which the runs take as their toolchain
        tc = self.tmp / 'tc-src' / 'build/release/stage1' / 'bin'
        tc.mkdir(parents=True)
        (tc / 'lean').write_text('#!/bin/sh\necho fakegithash\n')
        (tc / 'lake').write_text('#!/bin/sh\necho "Lake version 5.0.0-fake"\n')
        for tool in ('lean', 'lake'):
            (tc / tool).chmod(0o755)
        # a toolchain URL whose path names its fork commit, as the plan's toolchains/<commit>/ objects do
        (self.tmp / 'toolchains' / FORK_COMMIT).mkdir(parents=True)
        self.toolchain = tar_zst(self.tmp / 'tc-src', self.tmp / 'toolchains' / FORK_COMMIT / 'tc.tar.zst')
        self.tc_sha = sha256(self.toolchain)
        self.archives = {}
        self.head_tree(PROJECT / 'head')
        self.base_archive = tar_zst(PROJECT / 'base', self.tmp / 'base.tar.zst')
        self.work, self.abs = self.tmp / 'work', self.tmp / 'abs'
        self.lake = FakeLake()
        self.heartbeat_calls = []
        # {(module, side): used heartbeats of its command in each compile}; 10 in each where not listed
        self.hb_used = {}
        # the modules whose report has a second command with the same values
        self.hb_twice = set()
        # a container limited to 47.5 CPUs
        self.cpu_max = self.tmp / 'cpu.max'
        self.cpu_max.write_text('4750000 100000\n')
        for name, value in (('run_build', self.lake), ('heartbeat_compile', self.fake_heartbeats),
                            ('CGROUP_CPU_MAX', self.cpu_max)):
            patcher = mock.patch.object(chain, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)

    def head_tree(self, source, lakecache_tail=None):
        tree = self.tmp / f'head-{len(self.archives)}'
        shutil.copytree(source, tree)
        if lakecache_tail:
            with open(tree / 'tools/lakecache.sh', 'a') as f:
                f.write(lakecache_tail)
        self.head_archive = tar_zst(tree, self.tmp / f'head-{len(self.archives)}.tar.zst')
        self.archives[self.head_archive] = tree
        return self.head_archive

    def fake_heartbeats(self, tree, module, source, olean, env, usage):
        side = 'without' if usage is None else 'with'
        compile_ = sum((c['module'], c['side']) == (module, side) for c in self.heartbeat_calls)
        self.heartbeat_calls.append({'module': module, 'side': side, 'usage': usage, 'env': dict(env)})
        used = self.hb_used.get((module, side), [10] * 48)[compile_]
        row = f'\t{used}\t200000\t0\n'
        Path(olean).with_suffix('.hbreport').write_text(
            f'# heartbeat-report v1 module={module} thrown=0 kernel_thrown=0\n3:0\t{module.lower()}{row}'
            + (f'4:0\t{module.lower()}_2{row}' if module in self.hb_twice else ''))
        if usage is not None:
            # Reader's compile with recording reads a body (its .bodyreads lists one); the others' read none
            Path(olean).with_suffix('.bodyreads').write_text('Seed.f\n' if module == 'Reader' else '')
        return 0

    def sources(self):
        return ['--source-archive', f'{BASE}={self.base_archive}#{sha256(self.base_archive)}',
                '--source-archive', f'{HEAD}={self.head_archive}#{sha256(self.head_archive)}']

    def args(self, command, *extra, run='R1', sources=None, base=BASE, head=HEAD):
        return [command, '--run', run, '--role', 'implementer', '--store', self.store.root,
                *(self.sources() if sources is None else sources), '--base', base, '--head', head,
                '--target', 'ChainFix', '--toolchain', self.toolchain, '--sha256', self.tc_sha,
                '--work', self.work, '--abs', self.abs, *extra]

    def dir(self, phase, run='R1', **kw):
        return self.store.dir(run, phase, tc=self.tc_sha, **kw)

    def test_a_job_on_another_machine_than_its_runs_base_exits_before_it_builds(self):
        self.assertEqual(self.main(*self.args('run', '--phases', 'base')), 0, self.output)
        calls = len(self.lake.calls)
        for other in ({**MACHINE, 'type': 'n2-standard-64'}, {**MACHINE, 'cpu_model': 'Intel Xeon'}):
            with self.subTest(machine=other), mock.patch.object(chain, 'machine_info', lambda: dict(other)):
                self.assertEqual(self.main(*self.args('run', '--phases', 'arm:simp')), 2)
                self.assertIn('resubmit', self.output)
                self.assertEqual(len(self.lake.calls), calls)
        self.assertFalse((self.dir('arm-simp') / 'result.json').exists())
        self.assertEqual(self.main(*self.args('run', '--phases', 'arm:simp')), 0, self.output)
        self.assertEqual(len(self.lake.calls), calls + 1)

    def test_a_build_runs_as_many_commands_as_the_containers_cpu_limit_else_the_processors(self):
        nproc = len(os.sched_getaffinity(0))
        for text, jobs in (('4750000 100000\n', {'jobs': 48, 'from': 'cpu.max'}),
                           ('200000 100000\n', {'jobs': 2, 'from': 'cpu.max'}),
                           ('max 100000\n', {'jobs': nproc, 'from': 'nproc'}),
                           ('', {'jobs': nproc, 'from': 'nproc'}), (None, {'jobs': nproc, 'from': 'nproc'})):
            with self.subTest(cpu_max=text):
                if text is None:
                    self.cpu_max.unlink(missing_ok=True)
                else:
                    self.cpu_max.write_text(text)
                self.assertEqual(chain.build_jobs(), jobs)

    def test_a_tree_whose_lakecache_sets_another_job_count_is_refused_before_it_builds(self):
        self.head_tree(PROJECT / 'head', 'export LEAN_NUM_THREADS=64\n')
        self.assertEqual(self.main(*self.args('fresh')), 2)
        self.assertIn("sets LEAN_NUM_THREADS to '64', not the harness's 48", self.output)
        self.assertEqual(self.lake.calls, [])

    def test_an_arm_beside_a_base_built_at_another_job_count_is_refused_and_the_base_built_again(self):
        self.cpu_max.write_text('6400000 100000\n')
        self.assertEqual(self.main(*self.args('run', '--phases', 'base')), 0, self.output)
        self.cpu_max.write_text('4750000 100000\n')
        self.assertEqual(self.main(*self.args('run', '--phases', 'arm:simp')), 2)
        self.assertIn('arm-simp: this Job runs Lake with 48 commands at once, and the run\'s base phase ran it with 64',
                      self.output)
        self.assertEqual(len(self.lake.calls), 1)
        # the stored base's identity holds 64, so a run that lists it builds it again before the arm
        self.assertEqual(self.main(*self.args('run', '--phases', 'base,arm:simp')), 0, self.output)
        self.assertEqual([call['env']['LEAN_NUM_THREADS'] for call in self.lake.calls], ['64', '48', '48'])

    def test_run_builds_each_phase_once_and_a_second_run_skips_every_stored_phase(self):
        whatran = FIXTURES / 'whatran-50037287061-cut.jsonl'
        argv = self.args('run', '--phases', 'base,fresh,seconds,arm:', '--whatran', whatran)
        self.assertEqual(self.main(*argv), 0, self.output)
        self.assertEqual(len(self.lake.calls), 3)
        base, fresh, arm = (call['env'] for call in self.lake.calls)
        for env in (base, fresh, arm):
            self.assertEqual((env['LAKE_USAGE_CUTOFF'], env['LB_BENCHMARK'], env['LAKE_ARTIFACT_CACHE'],
                              env['MACHCSL_LAKE_REMOTE']), ('true', '1', 'false', 'off'))
            self.assertTrue(Path(env['LAKE_CACHE_DIR']).is_file())
            self.assertEqual(Path(env['LAKE_CACHE_DIR']).stat().st_size, 0)
            self.assertNotIn('LAKE_USAGE_CUTOFF_TRACE', env)
            self.assertTrue(env['PATH'].startswith(str(Path(env['LEAN_SYSROOT']) / 'bin')))
            self.assertEqual(env['LEAN_NUM_THREADS'], '48')
        self.assertEqual(fresh['LAKE_USAGE_CUTOFF_KEEP'], 'false')
        self.assertNotIn('LAKE_USAGE_CUTOFF_KEEP', base)
        self.assertEqual(arm['LAKE_USAGE_KEYS_OFF'], '')
        for phase in ('base', 'fresh', 'seconds', 'arm-all'):
            self.assertTrue((self.dir(phase) / 'result.json').is_file(), phase)
        self.assertTrue((self.dir('base') / 'workspace.tar.zst').is_file())
        self.assertTrue((self.dir('base') / 'records.tar.zst').is_file())
        self.assertTrue((self.dir('fresh') / 'records.tar.zst').is_file())
        self.assertFalse((self.dir('arm-all') / 'records.tar.zst').exists())
        result = json.loads((self.dir('arm-all') / 'result.json').read_text())
        self.assertEqual((result['lean_githash'], result['lake_version'], result['machine']),
                         ('fakegithash', 'Lake version 5.0.0-fake', MACHINE))
        self.assertEqual(result['build_jobs'], {'jobs': 48, 'from': 'cpu.max'})
        self.assertEqual(result['identity'], {'role': 'implementer', 'run': 'R1', 'base': BASE, 'head': HEAD,
                                              'toolchain_sha256': self.tc_sha, 'patch': 'none',
                                              'targets_digest': TARGETS_DIGEST, 'phase': 'arm-all', 'build_jobs': 48})
        self.assertEqual(self.main(*argv), 0, self.output)
        self.assertEqual(len(self.lake.calls), 3)
        code, report = self.report()
        self.assertEqual(code, 0, self.output)
        arm = report['runs']['R1']['arms']['arm-all']
        self.assertEqual((arm['compiled'], arm['kept']), (['Reader', 'Seed'], ['Other']))
        self.assertEqual((arm['control']['kept_compared'], arm['control']['kept_records_differ_only']), (1, 1))

    def test_a_staged_target_list_is_read_as_its_modules_and_one_with_another_sha256_is_refused(self):
        listed = self.tmp / 'targets.txt'
        listed.write_text('ChainFix\n\n')

        class FakeGcs:
            def download(self, bucket, name, dest):
                shutil.copyfile(listed, dest)
                return (bucket, name) == ('bucket', 'targets.txt')

        patcher = mock.patch.object(chain, 'Gcs', FakeGcs)
        patcher.start()
        self.addCleanup(patcher.stop)
        argv = self.args('base')
        at = argv.index('--target') + 1
        argv[at] = f'@gs://bucket/targets.txt#{sha256(listed)}'
        self.assertEqual(self.main(*argv), 0, self.output)
        # the same identity as the list given inline
        identity = json.loads((self.dir('base') / 'result.json').read_text())['identity']
        self.assertEqual(identity['targets_digest'], TARGETS_DIGEST)
        argv[at] = f'@gs://bucket/targets.txt#{"0" * 64}'
        self.assertEqual(self.main(*argv), 2)
        self.assertIn('its SHA-256 is not', self.output)

    def test_one_run_builds_both_overhead_phases_each_with_its_own_toolchain_and_identity(self):
        before = self.tmp / 'before-src' / 'bin'
        before.mkdir(parents=True)
        for tool, text in (('lean', 'echo beforegithash'), ('lake', 'echo "Lake version 4.0.0-before"')):
            (before / tool).write_text(f'#!/bin/sh\n{text}\n')
            (before / tool).chmod(0o755)
        archive = tar_zst(self.tmp / 'before-src', self.tmp / 'before.tar.zst')
        before_sha = sha256(archive)
        argv = self.args('run', '--phases', 'overhead-before,overhead-head', '--before-toolchain',
                         f'{archive}#{before_sha}')
        self.assertEqual(self.main(*argv), 0, self.output)
        sysroots = [Path(call['env']['LEAN_SYSROOT']) for call in self.lake.calls]
        self.assertEqual((sysroots[0].name, self.tc_sha in sysroots[1].parts), (before_sha, True))
        self.assertEqual([call['env']['LEAN_NUM_THREADS'] for call in self.lake.calls], ['48', '48'])
        # one pair, stored together under its head toolchain
        results = {phase: json.loads((self.store.dir('R1', phase, pair=self.tc_sha) / 'result.json').read_text())
                   for phase in ('overhead-before', 'overhead-head')}
        self.assertEqual({phase: (r['lean_githash'], r['identity']['toolchain_sha256'], r['identity']['pair'])
                          for phase, r in results.items()},
                         {'overhead-before': ('beforegithash', before_sha, self.tc_sha),
                          'overhead-head': ('fakegithash', self.tc_sha, self.tc_sha)})
        self.assertEqual({r['build_jobs']['jobs'] for r in results.values()}, {48})
        # a stored pair is skipped whole; a pair whose head is not stored builds its before phase again with it
        calls = len(self.lake.calls)
        self.assertEqual(self.main(*argv), 0, self.output)
        self.assertEqual(len(self.lake.calls), calls)
        (self.store.dir('R1', 'overhead-head', pair=self.tc_sha) / 'result.json').unlink()
        self.assertEqual(self.main(*argv), 0, self.output)
        self.assertEqual(len(self.lake.calls), calls + 2)
        for flags, why in (([], 'exactly when it names --before-toolchain'),
                           (['--before-toolchain', str(archive)], 'names its SHA-256')):
            with self.subTest(flags=flags):
                self.assertEqual(self.main(*self.args('run', '--phases', 'overhead-before,overhead-head', *flags)), 2)
                self.assertIn(why, self.output)
        self.assertEqual(self.main(*self.args('run', '--phases', 'overhead-head', '--before-toolchain',
                                              f'{archive}#{before_sha}')), 2)
        self.assertEqual(self.main(*self.args('run', '--phases', 'overhead-before', '--before-toolchain',
                                              f'{archive}#{before_sha}')), 2)
        self.assertIn('beside overhead-head', self.output)
        self.assertEqual(self.main(*self.args('overhead-before')), 2)

    def test_the_patch_is_checked_then_applied_to_every_checkout(self):
        self.assertEqual(self.main(*self.args('base', '--patch', PROJECT / 'patch.diff', '--patch-id', 'kc1')), 0,
                         self.output)
        self.assertIn("A line from the fixture's --patch.", (self.abs / 'NOTES.md').read_text())
        self.assertTrue((self.dir('base', patch='kc1') / 'result.json').is_file())
        bad = self.tmp / 'bad.diff'
        bad.write_text((PROJECT / 'patch.diff').read_text().replace(' The fixture project', ' Another project'))
        self.assertEqual(self.main(*self.args('base', '--patch', bad, '--patch-id', 'kc2')), 2)
        self.assertIn('does not apply', self.output)
        self.assertEqual(len(self.lake.calls), 1)
        self.assertFalse((self.dir('base', patch='kc2') / 'result.json').exists())

    def test_sources_come_from_exactly_one_of_a_bundle_and_archives(self):
        self.assertEqual(self.main(*self.args('base', '--repo-bundle', self.tmp / 'none.bundle')), 2)
        self.assertIn('exactly one of --repo-bundle and --source-archive', self.output)
        only_head = ['--source-archive', f'{HEAD}={self.head_archive}#{sha256(self.head_archive)}']
        self.assertEqual(self.main(*self.args('base', sources=only_head)), 2)
        self.assertIn(f'no --source-archive for {BASE}', self.output)
        wrong = ['--source-archive', f'{BASE}={self.base_archive}#{"0" * 64}']
        self.assertEqual(self.main(*self.args('base', sources=wrong)), 2)
        self.assertIn(f'its SHA-256 is not {"0" * 64}', self.output)
        self.assertEqual(self.lake.calls, [])
        repo = self.tmp / 'repo'
        shutil.copytree(PROJECT / 'base', repo)

        def git(*argv):
            return subprocess.run(['git', '-c', 'user.name=t', '-c', 'user.email=t@t', '-c', 'commit.gpgsign=false',
                                   *argv], cwd=repo, check=True, capture_output=True, text=True).stdout.strip()
        git('init', '-q')
        git('add', '-A')
        git('commit', '-q', '-m', 'base')
        base = git('rev-parse', 'HEAD')
        shutil.copytree(PROJECT / 'head', repo, dirs_exist_ok=True)
        git('add', '-A')
        git('commit', '-q', '-m', 'head')
        head = git('rev-parse', 'HEAD')
        git('bundle', 'create', str(self.tmp / 'repo.bundle'), '--all')
        argv = self.args('base', sources=['--repo-bundle', self.tmp / 'repo.bundle'], base=base, head=head)
        self.assertEqual(self.main(*argv), 0, self.output)
        self.assertEqual((self.abs / 'Seed.lean').read_text(), (PROJECT / 'base/Seed.lean').read_text())

    def test_the_arm_reads_back_its_key_set_before_any_build(self):
        whatran = FIXTURES / 'whatran-50037287061-cut.jsonl'
        self.head_tree(PROJECT / 'head', 'export LAKE_USAGE_KEYS_OFF=grind\n')
        self.assertEqual(self.main(*self.args('run', '--phases', 'base,arm:simp', run='R-replace')), 2)
        self.assertIn("reads LAKE_USAGE_KEYS_OFF back as 'grind', without simp", self.output)
        self.assertEqual(self.lake.calls, [])
        self.head_tree(PROJECT / 'head', 'export LAKE_USAGE_KEYS_OFF="${LAKE_USAGE_KEYS_OFF:+$LAKE_USAGE_KEYS_OFF,}inst"\n')
        argv = self.args('run', '--phases', 'base,arm:simp', '--round-keys', 'simp,inst', run='R-round')
        self.assertEqual(self.main(*argv), 2)
        self.assertIn('adds inst, keys of the round being measured', self.output)
        self.assertEqual(self.lake.calls, [])
        argv = self.args('run', '--phases', 'base,fresh,seconds,arm:simp,arm:', '--round-keys', 'simp,grind',
                         '--whatran', whatran, run='R-add')
        self.assertEqual(self.main(*argv), 0, self.output)
        result = json.loads((self.dir('arm-simp', run='R-add') / 'result.json').read_text())
        self.assertEqual((result['keys_off'], result['keys_off_readback'], result['keys_off_added']),
                         (['simp'], 'simp,inst', ['inst']))
        self.assertEqual((self.dir('arm-simp', run='R-add') / 'keys_off_readback').read_text().strip(), 'simp,inst')
        code, report = self.report()
        self.assertEqual(code, 0, self.output)
        self.assertEqual(report['runs']['R-add']['arms']['arm-simp']['keys_off_added'], ['inst'])

    def test_a_fresh_stored_without_heartbeats_is_not_reused_for_a_run_that_asks_for_them(self):
        self.assertEqual(self.main(*self.args('run', '--phases', 'fresh')), 0, self.output)
        self.assertEqual(len(self.lake.calls), 1)
        self.assertEqual(self.main(*self.args('run', '--phases', 'fresh', '--heartbeats', 'Reader,Other')), 0,
                         self.output)
        self.assertEqual(len(self.lake.calls), 2)
        self.assertEqual(sorted((c['module'], c['usage'] is not None) for c in self.heartbeat_calls),
                         [('Other', False), ('Other', True), ('Reader', False), ('Reader', True)])
        for call in self.heartbeat_calls:
            self.assertEqual((call['env']['LEAN_HEARTBEAT_REPORT'], call['env']['LAKE_NO_BUILD_LOCK']), ('1', '1'))
            self.assertNotIn('LAKE_USAGE_DECISIONS', call['env'])
        stored = self.dir('fresh-hbReader+Other')
        heartbeats = json.loads((stored / 'heartbeats.json').read_text())
        self.assertEqual((heartbeats['modules'], [r['compiles'] for r in heartbeats['values']]),
                         (['Reader', 'Other'], [1, 1]))
        self.assertEqual(json.loads((stored / 'result.json').read_text())['heartbeats_asked'], 'Reader,Other')
        self.assertEqual((heartbeats['format'], heartbeats['fork_commit'], heartbeats['toolchain_sha256']),
                         (chain.HB_FORMAT, FORK_COMMIT, self.tc_sha))
        self.assertEqual({r['module']: r['body_reads'] for r in heartbeats['values']}, {'Reader': True, 'Other': False})
        result = json.loads((stored / 'result.json').read_text())
        self.assertEqual((result['identity']['heartbeats'], result['identity']['heartbeats_cap']),
                         (chain.HB_FORMAT, 1000))
        del result['identity']['heartbeats']
        (stored / 'result.json').write_text(json.dumps(result))
        self.assertEqual(self.main(*self.args('run', '--phases', 'fresh', '--heartbeats', 'Reader,Other')), 0,
                         self.output)
        self.assertEqual(len(self.lake.calls), 3)
        self.assertEqual(self.main(*self.args('run', '--phases', 'fresh', '--heartbeats', 'Reader,Other',
                                              '--heartbeats-cap', '999')), 0, self.output)
        self.assertEqual(len(self.lake.calls), 4)
        self.assertEqual(json.loads((stored / 'result.json').read_text())['identity']['heartbeats_cap'], 999)

    def test_the_heartbeat_schedule_compiles_more_where_values_differ_and_adds_modules_of_the_ranking(self):
        # Other is exact. Reader's value without recording is 10 in every compile; with it, its median is 12 over the
        # first six compiles (d 2, past its bound of 1) and 10 over twelve (d 0). Seed's values without recording
        # differ: a noisy command, d 0 over six compiles, 4.5 over twelve (past its bound of 4) and 0 over twenty-four.
        reader_with = [12, 12, 10, 12, 10, 12] + [10] * 12
        seed_with = [11] * 6 + [20] * 6 + [11] * 12
        self.hb_used = {('Seed', 'without'): [10, 12, 11] * 8, ('Seed', 'with'): seed_with,
                        ('Reader', 'without'): [10] * 18, ('Reader', 'with'): reader_with}
        self.assertEqual(self.main(*self.args('run', '--phases', 'fresh', '--heartbeats', '1')), 0, self.output)
        # The ranking (all modules have 0 keyed queries, so by name) starts at Other; with fewer than 80 files whose
        # median d is not 0, the rest of the ranking is added: Reader to twelve compiles a side, past its bound at six,
        # and Seed to six. Then each of the two, a module with a noisy command, compiles six more, and Seed, past its
        # bound at twelve, goes on to twenty-four.
        self.assertEqual(collections.Counter((c['module'], c['side']) for c in self.heartbeat_calls),
                         {('Other', 'without'): 1, ('Other', 'with'): 1, ('Reader', 'without'): 18,
                          ('Reader', 'with'): 18, ('Seed', 'without'): 24, ('Seed', 'with'): 24})
        stored = self.dir('fresh-hb1')
        heartbeats = json.loads((stored / 'heartbeats.json').read_text())
        self.assertEqual((heartbeats['modules'], heartbeats['added'], heartbeats['extended']),
                         (['Other'], [['Reader', 'Seed']], ['Reader', 'Seed']))
        commands = {r['module']: r['commands'] for r in heartbeats['values']}
        self.assertEqual(commands['Seed'], [{'module': 'Seed', 'position': '3:0', 'command': 'seed',
                                             'without': [10, 12, 11] * 8, 'with': seed_with}])
        self.assertEqual(commands['Reader'][0]['with'], reader_with)
        with chain.zstd_tar(stored / 'hbreports.tar.zst') as tar:
            reports = sorted(m.name for m in tar if m.isfile())
        self.assertEqual(len(reports), 86)
        self.assertIn('./Seed/with4.hbreport', reports)

    def test_modules_are_added_until_enough_files_have_a_median_d_not_0_or_the_cap(self):
        self.hb_used = {('Seed', 'without'): [10, 12, 11] * 2, ('Seed', 'with'): [12] * 6}
        with mock.patch.multiple(chain, HB_ADD_MODULES=1, HB_TARGET_NONZERO=1):
            self.assertEqual(self.main(*self.args('run', '--phases', 'fresh', '--heartbeats', '1', run='R-target')),
                             0, self.output)
            self.assertEqual(self.main(*self.args('run', '--phases', 'fresh', '--heartbeats', '1', '--heartbeats-cap',
                                                  '2', run='R-cap')), 0, self.output)
        calls = len(self.lake.calls)
        self.assertEqual(self.main(*self.args('run', '--phases', 'fresh', '--heartbeats', '3', '--heartbeats-cap', '2',
                                              run='R-low')), 2)
        self.assertIn('--heartbeats-cap', self.output)
        self.assertEqual(len(self.lake.calls), calls)
        target = json.loads((self.dir('fresh-hb1', run='R-target') / 'heartbeats.json').read_text())
        self.assertEqual((target['modules'], target['added'], target['extended']),
                         (['Other'], [['Reader'], ['Seed']], []))
        cap = json.loads((self.dir('fresh-hb1', run='R-cap') / 'heartbeats.json').read_text())
        self.assertEqual((cap['modules'], cap['added'], cap['extended']), (['Other'], [['Reader']], []))

    def test_the_n_form_counts_files_whose_median_d_is_not_0_toward_its_target(self):
        # Other has two noisy commands of d 1: one file of median d 1, so a target of 2 adds the rest of the ranking
        self.hb_twice = {'Other'}
        self.hb_used = {('Other', 'without'): [10, 12, 11] * 4, ('Other', 'with'): [12] * 12}
        with mock.patch.multiple(chain, HB_ADD_MODULES=1, HB_TARGET_NONZERO=2):
            self.assertEqual(self.main(*self.args('run', '--phases', 'fresh', '--heartbeats', '1')), 0, self.output)
        heartbeats = json.loads((self.dir('fresh-hb1') / 'heartbeats.json').read_text())
        self.assertEqual((heartbeats['added'], heartbeats['extended']), ([['Reader'], ['Seed']], ['Other']))
        self.assertEqual([len(r['commands']) for r in heartbeats['values'] if r['module'] == 'Other'], [2])

    def test_the_fork_halfs_files_count_toward_the_target(self):
        # values for the twelve compiles a side of each of the two runs that compile Seed
        self.hb_used = {('Seed', 'without'): [10, 12, 11] * 8, ('Seed', 'with'): [12] * 24}
        fork = self.tmp / 'forkhb' / FORK_COMMIT
        fork.mkdir(parents=True)
        (fork / 'heartbeats.json').write_text(json.dumps(hb_half(*balanced_records(), sha=self.tc_sha)))
        pairs = self.tmp / 'forkhb-pairs' / FORK_COMMIT
        pairs.mkdir(parents=True)
        # five files of two noisy commands each: ten commands, but five files toward the target
        (pairs / 'heartbeats.json').write_text(json.dumps(hb_half(*[
            synthetic_record(f'P{i}', [(f'c{j}', [100, 102, 101] * 2, [102] * 6) for j in range(2)])
            for i in range(5)],
            sha=self.tc_sha)))
        with mock.patch.multiple(chain, HB_ADD_MODULES=1, HB_TARGET_NONZERO=10):
            self.assertEqual(self.main(*self.args('run', '--phases', 'fresh', '--heartbeats', '1', '--fork-hb', fork,
                                                  run='R-fork')), 0, self.output)
            self.assertEqual(self.main(*self.args('run', '--phases', 'fresh', '--heartbeats', '1', '--fork-hb', pairs,
                                                  run='R-pairs')), 0, self.output)
            self.assertEqual(self.main(*self.args('run', '--phases', 'fresh', '--heartbeats', '1', run='R-alone')),
                             0, self.output)
        with_fork = json.loads((self.dir('fresh-hb1', run='R-fork') / 'heartbeats.json').read_text())
        self.assertEqual((with_fork['added'], with_fork['extended'], with_fork['fork_nonzero']), ([], [], 10))
        with_pairs = json.loads((self.dir('fresh-hb1', run='R-pairs') / 'heartbeats.json').read_text())
        self.assertEqual((with_pairs['added'], with_pairs['extended'], with_pairs['fork_nonzero']),
                         ([['Reader'], ['Seed']], ['Seed'], 5))
        alone = json.loads((self.dir('fresh-hb1', run='R-alone') / 'heartbeats.json').read_text())
        self.assertEqual((alone['added'], alone['extended'], alone['fork_nonzero']),
                         ([['Reader'], ['Seed']], ['Seed'], 0))
        calls = len(self.lake.calls)
        (fork / 'heartbeats.json').write_text(json.dumps(hb_half(*balanced_records(), sha='0' * 64)))
        self.assertEqual(self.main(*self.args('run', '--phases', 'fresh', '--heartbeats', '1', '--fork-hb', fork,
                                              run='R-other')), 2)
        self.assertIn('0' * 64, self.output)
        self.assertEqual(len(self.lake.calls), calls)

    def test_the_stored_records_give_a_modules_usage(self):
        self.assertEqual(self.main(*self.args('base')), 0, self.output)
        records = self.dir('base') / 'records.tar.zst'
        self.assertEqual(chain.usage_from_records(records, 'Reader'), {'keyedQueries': [], 'keep': True})
        with self.assertRaises(chain.Refusal):
            chain.usage_from_records(records, 'Missing')


class HeartbeatTest(Case):
    def test_the_n_form_ranks_the_modules_by_their_keyed_queries(self):
        lib = self.tmp / 'lib'
        # each kind of retrieval counts: A's 3 strict queries, B.C's 4 root buckets read whole, D's 5 unification
        # queries over two tries, E's 1 root bucket; F records none
        trees = {'A': [[SIMP, 0, [[0]] * 3, [], []]], 'B.C': [[SIMP, 1, [], [], [0] * 4]],
                 'D': [[INSTANCES, 0, [], [[0, 1]] * 2, []], [SIMP, 0, [], [[1]] * 3, []]], 'E': [[SIMP, 0, [], [], [0]]],
                 'F': None}
        for module, rows in trees.items():
            path = lib / (module.replace('.', '/') + '.usepack')
            path.parent.mkdir(parents=True, exist_ok=True)
            usage = {'version': 32}
            if rows:
                usage['treeQueries'] = {'keys': '', 'names': '', 'symbols': '', 'trees': rows}
            path.write_bytes(pack(usage))
        self.assertEqual(chain.heartbeat_selection(lib, '2'), (['D', 'B.C'], ['A', 'E', 'F']))
        self.assertEqual(chain.heartbeat_selection(lib, '3'), (['D', 'B.C', 'A'], ['E', 'F']))
        self.assertEqual(chain.heartbeat_selection(lib, 'E,A'), (['E', 'A'], []))
        with self.assertRaises(chain.Refusal):
            chain.heartbeat_selection(lib, 'A,Missing')

    def test_the_n_form_picks_reader_from_the_keyed_capture(self):
        lib = self.tmp / 'lib'
        lib.mkdir()
        subprocess.run(['tar', '--zstd', '-xf', CAPTURE5 / 'fresh.usepacks.tar.zst', '-C', lib], check=True)
        self.assertEqual(chain.heartbeat_selection(lib, '1'), (['Reader'], ['ReaderMod', 'Other']))

    def test_a_heartbeat_compile_runs_with_elab_async_off_and_its_sides_have_one_length(self):
        bin_dir = self.tmp / 'bin'
        bin_dir.mkdir()
        (bin_dir / 'lake').write_text('#!/bin/sh\nprintf "%s\\n" "$@" > "$ARGV_OUT"\n')
        (bin_dir / 'lake').chmod(0o755)
        env = {**os.environ, 'PATH': f'{bin_dir}:{os.environ["PATH"]}', 'ARGV_OUT': str(self.tmp / 'argv')}
        source = self.tmp / 'M.lean'
        argvs = {}
        for side in ('without', 'with'):
            olean = self.tmp / f'{chain.HB_SIDE_DIRS[side]}0' / 'Linux.M.olean'
            usage = olean.with_suffix('.usage') if side == 'with' else None
            self.assertEqual(chain.heartbeat_compile(self.tmp, 'Linux.M', source, olean, env, usage), 0)
            argvs[side] = (self.tmp / 'argv').read_text().splitlines()
            self.assertEqual(argvs[side][:4], ['--no-build', 'lean', str(source), '--'])
            self.assertIn('-DElab.async=false', argvs[side][4:])
        # the sides differ in recording alone: the compile without it padded to the lengths of the one with it
        self.assertEqual(argvs['with'][-1], f'--usage={self.tmp / chain.HB_SIDE_DIRS["with"]}0/Linux.M.usage')
        self.assertEqual(argvs['without'][-1].rstrip('/'), '--root=.')
        self.assertEqual([len(a) for a in argvs['without']], [len(a) for a in argvs['with']])

    def test_a_modules_record_holds_each_commands_values_and_the_rows_its_reports_disagree_on(self):
        record = noise_record('hb-noise5-v8dkb', 'grind_10317', compiles=3)
        self.assertEqual((record['compiles'], record['differ'], len(record['commands'])), (3, [], 9))
        self.assertIn({'module': 'hb-noise5-v8dkb/grind_10317', 'position': '18:0',
                       'command': 'Lean.Parser.Command.declaration', 'without': [597051, 596934, 596980],
                       'with': [597087, 597019, 596975]}, record['commands'])
        rows = [('1:0', 'foo', 10), ('3:0', 'bar', 20), ('5:0', 'Lean.Parser.Command.eoi', 0, 0, 0)]
        same = [hbreport(rows)] * 3

        def differ(without, with_usage):
            return [(r['position'], r['command']) for r in chain.hb_record('M', without, with_usage, False)['differ']]
        self.assertEqual(differ(same, same), [])
        self.assertEqual(differ(same, [hbreport(rows), hbreport(rows, thrown=1), hbreport(rows)]), [('-', '<header>')])
        short = [hbreport(rows), hbreport(rows[:1] + rows[2:]), hbreport(rows)]
        self.assertEqual(differ(short, same), [('3:0', 'bar')])
        self.assertEqual(differ(same, short), [('3:0', 'bar')])
        self.assertEqual(differ(same, same[:2] + [hbreport([rows[0], ('3:0', 'bar', 20, 100000, 0), rows[2]])]),
                         [('3:0', 'bar')])
        self.assertEqual(differ([hbreport([rows[0], ('3:0', 'bar', 20, 200000, 1), rows[2]])] + same[:2], same),
                         [('3:0', 'bar')])
        self.assertEqual(differ(same, same[:2] + [hbreport([rows[0], ('3:0', 'baz', 20), rows[2]])]),
                         [('3:0', 'bar'), ('3:0', 'baz')])
        record = chain.hb_record('M', short, same, False)
        self.assertEqual([c['command'] for c in record['commands']], ['foo', 'Lean.Parser.Command.eoi'])
        self.assertEqual(record['differ'][0]['without'], [[20, 200000, 0], None, [20, 200000, 0]])
        outside = hbreport(rows + [('-', '<outside>', 7)])
        record = chain.hb_record('M', [outside, hbreport(rows), outside], [outside] * 3, False)
        self.assertEqual((record['differ'], record['commands'][-1]),
                         ([], {'module': 'M', 'position': '-', 'command': '<outside>', 'without': [7, 0, 7],
                               'with': [7, 7, 7]}))
        with self.assertRaises(chain.Refusal):
            chain.hb_record('M', same, same[:2], False)
        with self.assertRaises(chain.Refusal):
            chain.hb_record('M', ['not a report\n'], same[:1], False)

    def test_an_exact_command_whose_two_values_differ_fails_only_once_each_side_stays_one_value_through_twelve(self):
        self.assertEqual(hbverdict('c', [10], [10]), {'verdict': 'exact'})
        self.assertEqual(hbverdict('c', [10] * 6, [10] * 6), {'verdict': 'exact'})
        self.assertEqual(hbverdict('c', [10], [11]), {'verdict': 'UNKNOWN'})
        self.assertEqual(hbverdict('c', [10] * 11, [11] * 11), {'verdict': 'UNKNOWN'})
        self.assertEqual(hbverdict('c', [10] * 12, [11] * 12), {'verdict': 'fail'})
        # a side that varies within the twelve makes it noisy
        self.assertEqual(hbverdict('c', [10] * 12, [11] * 11 + [10]), {'verdict': 'noisy', 'd': 1, 'bound': 1})
        self.assertEqual(hbverdict('hbprobe.kind.simp', [10], [11]), {'verdict': 'fail'})
        simp1 = noise_record('hb-noise-222qb', 'simp1', compiles=1)
        self.assertEqual(len(simp1['commands']), 18)
        self.assertEqual({chain.hbcompare(c['command'], c['without'], c['with'])['verdict'] for c in simp1['commands']},
                         {'exact'})

    def test_a_command_whose_values_vary_with_recording_alone_is_noisy_with_a_bound_of_1(self):
        off = [100000] * 6
        # no share of the value bounds d: 200, half the compiles with recording 400 more, is past 1
        self.assertEqual(hbverdict('c', off, [100000] * 3 + [100400] * 3), {'verdict': 'fail', 'd': 200, 'bound': 1})
        # the fork half's grind_ite row outside every command, 1 of 6 at its value without recording (Job
        # linux-l4034-nt-656996d4-5ffjx)
        self.assertEqual(hbverdict('<outside>', [2576039] * 6, [2576039] + [2576040] * 5),
                         {'verdict': 'noisy', 'd': 1, 'bound': 1})
        self.assertEqual(hbverdict('c', [10, 10, 10], [10, 11, 10]), {'verdict': 'noisy', 'd': 0, 'bound': 1})
        self.assertEqual(hbverdict('hbprobe.kind.simp', [10, 10, 10], [10, 11, 10]), {'verdict': 'fail'})
        self.assertEqual(hbverdict('hbprobe.site.read-states', off, [100000] * 5 + [100001]), {'verdict': 'fail'})
        check = chain.hb_check(None, [synthetic_record('M', [('c', off, [100000] * 5 + [100001])])], {})
        self.assertEqual(([(r['command'], r['d']) for r in check['noisy']], check['differ']), ([('c', 0)], []))
        # past its bound at six, twelve and twenty-four compiles a side, the last of which judges it
        check = chain.hb_check(None, [synthetic_record('M', [('c', off * 4, ([100000] * 3 + [100400] * 3) * 4)])], {})
        self.assertEqual([(r['command'], r['why']) for r in check['differ']], [('c', 'its d is past its bound')])

    def test_a_failing_command_says_why(self):
        # a control not +1, a probe that is not exact, an exact command whose two values differ through twelve
        # compiles, a d past its bound through twenty-four
        record = synthetic_record('M', [('hbprobe.control.base', [50] * 24, [52] * 24),
                                        ('hbprobe.kind.simp', [10] * 24, [11] * 24),
                                        ('hbprobe.control.hbprobe.kind.simp', [10] * 24, [11] * 24),
                                        ('c', [100] * 24, [101] * 24), ('n', [100, 101] * 12, [110] * 24)])
        why = {r['command']: r['why'] for r in chain.hb_check(None, [record], {})['differ']}
        self.assertEqual(sorted(why), ['c', 'hbprobe.control.base', 'hbprobe.kind.simp', 'n'])
        self.assertEqual(len(set(why.values())), 4, why)

    def test_a_kind_probe_that_half_its_compiles_with_recording_leave_at_its_value_covers_nothing(self):
        grind = [200] * 3 + [201] * 3
        commands = replaced(replaced([(name, off * 6, on * 6) for name, off, on in PROBES], 'hbprobe.kind.grind',
                                     [200] * 6, grind), 'hbprobe.control.hbprobe.kind.grind', [200] * 6, [201] * 6)
        check = chain.hb_check([probe_record(commands)], [], {})
        self.assertEqual((check['coverage']['grind'], [r['command'] for r in check['differ']]),
                         (None, ['hbprobe.kind.grind']))
        self.assertIn('no exact hbprobe.kind.grind command', check['failures'])

    def test_a_kind_probe_that_an_exception_names_covers_nothing(self):
        named = {('heartbeatReportProbe', 'hbprobe.kind.simp'): 'the heartbeat probe control'}
        check = chain.hb_check([probe_record()], [], named)
        self.assertIsNone(check['coverage']['simp'])
        self.assertIn('no exact hbprobe.kind.simp command', check['failures'])
        self.assertEqual(chain.hb_check([probe_record()], [], {})['failures'], [])

    def test_hbcompare_bounds_a_noisy_commands_d_by_twice_its_spread_without_recording_or_1_whichever_is_larger(self):
        off = [99995, 100000, 100005]
        self.assertEqual(hbverdict('c', off, [v + 20 for v in off]), {'verdict': 'noisy', 'd': 20, 'bound': 20})
        self.assertEqual(hbverdict('c', off, [v + 21 for v in off])['verdict'], 'fail')
        self.assertEqual(hbverdict('c', off, [v - 21 for v in off])['verdict'], 'fail')
        # no share of the value: 0.5% of it would allow 500
        self.assertEqual(hbverdict('c', off, [v + 500 for v in off]), {'verdict': 'fail', 'd': 500, 'bound': 20})
        off = [995, 1000, 1005]
        self.assertEqual(hbverdict('c', off, [v + 20 for v in off]), {'verdict': 'noisy', 'd': 20, 'bound': 20})
        self.assertEqual(hbverdict('c', off, [v + 21 for v in off])['verdict'], 'fail')
        # a command half-equal with recording at a small value: its bound is the floor of 1 heartbeat
        self.assertEqual(hbverdict('c', [26] * 6, [25, 25, 26, 26, 26, 25]),
                         {'verdict': 'noisy', 'd': -0.5, 'bound': 1})
        self.assertEqual(hbverdict('c', [26] * 6, [23, 23, 26, 26, 26, 23]),
                         {'verdict': 'fail', 'd': -1.5, 'bound': 1})
        self.assertEqual(hbverdict('c', [26] * 6, [26, 26, 26, 28, 28, 28]),
                         {'verdict': 'noisy', 'd': 1, 'bound': 1})
        self.assertEqual(hbverdict('c', [26] * 6, [26, 26, 26, 30, 30, 30]),
                         {'verdict': 'fail', 'd': 2, 'bound': 1})
        record = noise_record('hb-noise-222qb', 'grind_10160')
        verdicts = [(c['command'], chain.hbcompare(c['command'], c['without'], c['with'])) for c in record['commands']]
        self.assertEqual([(name, v['verdict'], v['d']) for name, v in verdicts if 'd' in v], [
            ('PreInt.instSetoid', 'noisy', -81), ('Lean.Parser.Command.declaration', 'noisy', 15),
            ('MyInt.pos_iff_gt_0', 'noisy', 7), ('Lean.Parser.Command.declaration', 'noisy', -22),
            ('<outside>', 'noisy', -33)])

    def test_a_control_row_is_one_more_with_recording_than_its_one_value_without_in_every_compile(self):
        self.assertEqual(hbverdict('hbprobe.control.hbprobe.kind.simp', [100] * 3, [101] * 3),
                         {'verdict': 'control'})
        self.assertEqual(hbverdict('hbprobe.control.base', [50], [51]), {'verdict': 'control'})
        for without, with_usage in (([100], [100]), ([100], [102]), ([100] * 3, [101, 102, 101]),
                                    ([100, 102, 101], [101, 103, 102])):
            with self.subTest(without=without, with_usage=with_usage):
                self.assertEqual(hbverdict('hbprobe.control.hbprobe.kind.simp', without, with_usage),
                                 {'verdict': 'fail'})
        check = chain.hb_check([probe_record(replaced(
            [(name, off * 3, on * 3) for name, off, on in PROBES], 'hbprobe.control.hbprobe.kind.simp', [100, 102, 101],
            [101, 103, 102]))], [], {})
        self.assertEqual([r['command'] for r in check['differ']], ['hbprobe.control.hbprobe.kind.simp'])
        self.assertEqual((check['noisy'], check['compared_commands']), ([], 4))
        self.assertEqual([(r['command'], r['verdict']) for r in chain.hb_check([probe_record()], [], {})['controls']],
                         [('hbprobe.control.hbprobe.kind.simp', 'control'),
                          ('hbprobe.control.hbprobe.kind.grind', 'control'),
                          ('hbprobe.control.hbprobe.kind.inst', 'control'),
                          ('hbprobe.control.hbprobe.site.read-states.«simp»', 'control'),
                          ('hbprobe.control.base', 'control')])

    def test_each_kind_and_site_probe_needs_its_control_and_the_fork_half_its_base_control(self):
        check = chain.hb_check([probe_record()], [], {})
        self.assertEqual((check['differ'], check['failures']), ([], []))
        for control, probe in (
                ('hbprobe.control.hbprobe.kind.grind', 'hbprobe.kind.grind'),
                ('hbprobe.control.hbprobe.site.read-states.«simp»', 'hbprobe.site.«read-states».simp')):
            with self.subTest(control=control):
                check = chain.hb_check([probe_record([c for c in PROBES if c[0] != control])], [], {})
                self.assertEqual([r['command'] for r in check['differ']], [probe])
        check = chain.hb_check([probe_record([c for c in PROBES if c[0] != 'hbprobe.kind.inst'])], [], {})
        self.assertEqual(check['differ'], [])
        without_base = [c for c in PROBES if c[0] != 'hbprobe.control.base']
        check = chain.hb_check([probe_record(without_base)], [], {})
        self.assertEqual(check['failures'], ['the fork half has no hbprobe.control.base row'])
        check = chain.hb_check([probe_record(without_base)], balanced_records(), {})
        self.assertEqual(check['failures'], ['the fork half has no hbprobe.control.base row'])
        self.assertEqual(chain.hb_check(None, [probe_record(without_base)], {})['failures'], [])

    def test_a_probe_command_whose_values_without_recording_differ_fails(self):
        self.assertEqual(hbverdict('hbprobe.kind.grind', [200, 202, 201], [200, 202, 201]), {'verdict': 'fail'})
        self.assertEqual(hbverdict('hbprobe.site.«read-states».simp', [4, 5, 4], [4, 5, 4]),
                         {'verdict': 'fail'})
        self.assertEqual(hbverdict('ordinary', [200, 202, 201], [200, 202, 201])['verdict'], 'noisy')
        noisy_grind = replaced(replaced([(name, off * 6, on * 6) for name, off, on in PROBES], 'hbprobe.kind.grind',
                                        [200, 202, 201] * 2, [200, 202, 201] * 2),
                               'hbprobe.control.hbprobe.kind.grind', [200] * 6, [201] * 6)
        check = chain.hb_check([probe_record(noisy_grind)], [], {})
        self.assertEqual(([r['command'] for r in check['differ']], check['noisy']), (['hbprobe.kind.grind'], []))

    def test_hbcompare_reads_unknown_where_its_modules_schedule_is_not_complete(self):
        self.assertEqual(hbverdict('c', [10], [10], complete=False), {'verdict': 'UNKNOWN'})
        check = chain.hb_check(None, [noise_record('hb-noise4-d2f9m', 'grind_10317', compiles=1)], {})
        self.assertEqual((len(check['unknown_commands']), check['differ']), (9, []))
        self.assertTrue(any('schedule' in line for line in check['unknown']), check['unknown'])

    def test_hbschedule_takes_a_varying_module_to_six_compiles_then_twelve_and_twenty_four_where_the_rule_needs_them(
            self):
        self.assertEqual(chain.hbschedule(noise_record('hb-noise4-d2f9m', 'grind_10317', compiles=1)), 5)
        self.assertEqual(chain.hbschedule(noise_record('hb-noise4-d2f9m', 'grind_10317', compiles=3)), 3)
        self.assertEqual(chain.hbschedule(noise_record('hb-noise4-d2f9m', 'grind_10317')), 0)
        self.assertEqual(chain.hbschedule(noise_record('hb-noise-222qb', 'simp1', compiles=1)), 0)
        self.assertEqual(chain.hbschedule(probe_record()), 0)
        # a row its reports disagree on
        rows = [('1:0', 'c', 10)]
        self.assertEqual(chain.hbschedule(chain.hb_record('M', [hbreport(rows)], [hbreport(rows, thrown=1)], False)), 5)
        # noisy within its bound at six
        self.assertEqual(chain.hbschedule(synthetic_record('M', [('c', [10] * 6, [10, 11, 10, 10, 10, 10])])), 0)
        # each side one value and the two differing: twelve, where it is judged
        self.assertEqual(chain.hbschedule(synthetic_record('M', [('c', [10] * 6, [11] * 6)])), 6)
        self.assertEqual(chain.hbschedule(synthetic_record('M', [('c', [10] * 12, [11] * 12)])), 0)
        # past its bound of 2: twelve, then twenty-four, unless it is back within it at twelve
        self.assertEqual(chain.hbschedule(synthetic_record('M', [('c', [100, 101] * 3, [110] * 6)])), 6)
        self.assertEqual(chain.hbschedule(synthetic_record('M', [('c', [100, 101] * 6, [110] * 12)])), 12)
        self.assertEqual(chain.hbschedule(synthetic_record('M', [('c', [100, 101] * 12, [110] * 24)])), 0)
        # a module the N form topped up from twelve to eighteen with a command past its bound goes on to twenty-four
        self.assertEqual(chain.hbschedule(synthetic_record('M', [('c', [100, 101] * 9, [110] * 18)])), 6)
        # at thirty, a command past its bound fails and one within it passes
        record = synthetic_record('M', [('c', [100, 101] * 15, [110] * 30), ('n', [100, 101] * 15, [102] * 30)])
        self.assertEqual(chain.hbschedule(record), 0)
        self.assertEqual([(c['command'], v['verdict']) for c, v in chain.hb_verdicts(record)],
                         [('c', 'fail'), ('n', 'noisy')])
        self.assertEqual(chain.hbschedule(synthetic_record('M', [('c', [100, 101] * 6, [110] * 5 + [100] * 7)])), 0)

    def test_the_sign_test_counts_one_median_d_per_file(self):
        def test(*files):
            return chain.hb_sign_test([{'module': f'F{i}', 'd': d} for i, ds in enumerate(files) for d in ds])
        self.assertEqual(test(*[[1]] * 10),
                         {'noisy': 10, 'files': 10, 'n': 10, 'k': 10, 'p': 1 / 1024, 'result': 'fail'})
        self.assertEqual(test(*[[1]] * 9, [-1]),
                         {'noisy': 10, 'files': 10, 'n': 10, 'k': 9, 'p': 11 / 1024, 'result': 'pass'})
        self.assertEqual(test(*[[1]] * 9), {'noisy': 9, 'files': 9, 'n': 9, 'k': 9, 'p': 1 / 512, 'result': 'UNKNOWN'})
        # a file of several noisy commands counts once, by its median d; one whose median d is 0 not at all
        self.assertEqual(test([1, 1, -5], *[[1]] * 9),
                         {'noisy': 12, 'files': 10, 'n': 10, 'k': 10, 'p': 1 / 1024, 'result': 'fail'})
        self.assertEqual(test([1, -1], *[[1]] * 9),
                         {'noisy': 11, 'files': 10, 'n': 9, 'k': 9, 'p': 1 / 512, 'result': 'UNKNOWN'})
        # ten noisy commands in one file are one file
        self.assertEqual(test([1] * 10), {'noisy': 10, 'files': 1, 'n': 1, 'k': 1, 'p': 1 / 2, 'result': 'UNKNOWN'})

    def test_the_planted_sign_test_control_counts_one_median_d_per_file(self):
        # 10 files of d +1, -1, -1 (spread 2): each file's median d is -1; shifted up by 2 they are 3, 1, 1, median 1
        records = [synthetic_record(f'F{i}', [(f'c{j}', [100, 102, 101] * 2, [101 + d] * 6)
                                              for j, d in enumerate((1, -1, -1))]) for i in range(10)]
        check = chain.hb_check(None, records, {})
        self.assertEqual({k: check['sign_test'][k] for k in ('noisy', 'files', 'n', 'k', 'p', 'result')},
                         {'noisy': 30, 'files': 10, 'n': 10, 'k': 0, 'p': 1, 'result': 'pass'})
        self.assertEqual({k: check['plants']['sign_test'][k] for k in ('noisy', 'files', 'n', 'k', 'p', 'result')},
                         {'noisy': 30, 'files': 10, 'n': 10, 'k': 10, 'p': 1 / 1024, 'result': 'caught'})

    def test_ten_files_of_two_commands_up_and_one_down_fail_the_per_file_sign_test_not_the_per_command_p(self):
        records = [synthetic_record(f'F{i}', [(f'c{j}', [100, 102, 101] * 2, [101 + d] * 6)
                                              for j, d in enumerate((1, 1, -1))]) for i in range(10)]
        check = chain.hb_check([probe_record()], records, {})
        commands = check['figures']['commands']
        self.assertEqual(commands, {'noisy': 30, 'n': 30, 'k': 20,
                                    'p': sum(math.comb(30, i) for i in range(20, 31)) / 2 ** 30})
        self.assertAlmostEqual(commands['p'], 0.049, places=3)
        self.assertEqual({k: check['sign_test'][k] for k in ('files', 'n', 'k', 'p', 'result')},
                         {'files': 10, 'n': 10, 'k': 10, 'p': 1 / 1024, 'result': 'fail'})
        self.assertEqual(check['failures'], [
            'the sign test fails: 10 of 10 files with a median d not 0 have it above 0, p 0.000977 < 0.001'])

    def test_the_per_command_sign_test_never_sets_the_exit(self):
        # five files of five commands shifted up by 1, five of one shifted down by 1, within its spread of 2
        up = [synthetic_record(f'U{i}', [(f'c{j}', [100, 102, 101] * 2, [102] * 6) for j in range(5)])
              for i in range(5)]
        down = [synthetic_record(f'D{i}', [('c0', [100, 102, 101] * 2, [100] * 6)]) for i in range(5)]
        code, check = self.hbcheck(self.fork_dir(*up, *down, probe_record()))
        self.assertEqual(code, 0, self.output)
        self.assertEqual(check['figures']['commands'], {'noisy': 30, 'n': 30, 'k': 25, 'p': 174437 / 2 ** 30})
        self.assertEqual({k: check['sign_test'][k] for k in ('files', 'n', 'k', 'p', 'result')},
                         {'files': 10, 'n': 10, 'k': 5, 'p': 638 / 1024, 'result': 'pass'})
        self.assertEqual((check['failures'], check['unknown']), ([], []))

    def test_the_planted_spread_control_fails_the_sign_test_on_twelve_files_resampled_from_the_noise_jobs(self):
        def shifted_median(record):
            # over the commands whose values without recording differ: d with each value with shifted by the spread
            ds = [statistics.median(v + max(c['without']) - min(c['without']) for v in c['with'])
                  - statistics.median(c['without']) for c in record['commands'] if len(set(c['without'])) > 1]
            return statistics.median(ds) if ds else None
        records = [noise_record(path.parent.name, path.name) for path in sorted(HB_NOISE.glob('*/*'))]
        # simp1 has no noisy command; each grind test's shifted median is above 0, so every draw from them is too
        pool = [record for record in records if (shifted_median(record) or 0) > 0]
        self.assertEqual([r['module'] for r in pool], [f'{job}/{test}' for job, test in NOISE_TESTS])
        files = [renamed(r, f'{r["module"]}#{i}') for i, r in enumerate(random.Random(4034).choices(pool, k=12))]
        code, check = self.hbcheck(self.fork_dir(*files, probe_record()))
        self.assertEqual(code, 0, self.output)
        # the draw holds grind_10160, whose median d is -22, five times
        self.assertEqual({k: check['sign_test'][k] for k in ('files', 'n', 'k', 'p', 'result')},
                         {'files': 12, 'n': 12, 'k': 7, 'p': 1586 / 4096, 'result': 'pass'})
        self.assertEqual({k: check['plants']['sign_test'][k] for k in ('files', 'n', 'k', 'p', 'result')},
                         {'files': 12, 'n': 12, 'k': 12, 'p': 1 / 4096, 'result': 'caught'})

    def test_hbcheck_reports_the_per_command_figures_and_the_bound_failures_without_judging_them(self):
        def noisy(*ds, off=(100, 102, 101)):
            # twenty-four compiles a side, which judge a command past its bound
            return [(f'c{i}', list(off) * 8, [sorted(off)[1] + d] * 24) for i, d in enumerate(ds, 1)]
        # d by file: D [10] (past its bound of 8), A [1, 1, 6] (6 past its bound of 4), B [-1, 1, 0], C [-2]: of the 8
        # noisy commands, 7 have d not 0 and 5 of those d above 0. Same-file pairs of d not 0: A's 3 (all one sign)
        # and B's 1 (not); independent shifts would agree in 25/49 + 4/49 of pairs.
        records = [synthetic_record('D', noisy(10, off=(1000, 1004, 1002))), synthetic_record('A', noisy(1, 1, 6)),
                   synthetic_record('B', noisy(-1, 1, 0)), synthetic_record('C', noisy(-2))]
        check = chain.hb_check(None, records, {})
        self.assertEqual(check['figures'], {
            'commands': {'noisy': 8, 'n': 7, 'k': 5, 'p': 29 / 128},
            'agreement': {'pairs': 4, 'same_sign': 3, 'share': 3 / 4, 'expected': 29 / 49},
            'bound_failures': [
                {'module': 'A', 'position': '3:0', 'command': 'c3', 'd': 6, 'bound': 4, 'median_off': 101,
                 'spread_off': 2},
                {'module': 'D', 'position': '1:0', 'command': 'c1', 'd': 10, 'bound': 8, 'median_off': 1002,
                 'spread_off': 4}]})
        self.assertEqual(check['failures'], ["heartbeat rows differ with no exception named: ['D c1', 'A c3']"])

    def test_hbcheck_gives_the_quartiles_of_the_files_median_shifts_in_heartbeats_and_as_a_share_of_their_value(self):
        # A file's d and median value without recording: A 4 of 1000; B 2 (its commands' 1, 2 and 6, mean 3) of 400
        # (200, 400 and 3000: mean 1200, and 450 the median of all nine values); C 1 of 0; D -10 of 5000; E 0 of
        # 10000; F 2 of 2000, a share of exactly 0.1%
        records = [synthetic_record('A', [('c1', [998, 1000, 1002] * 2, [1004] * 6)]),
                   synthetic_record('B', [('c1', [100, 200, 700] * 2, [201] * 6),
                                          ('c2', [300, 400, 450] * 2, [402] * 6),
                                          ('c3', [2990, 3000, 3010] * 2, [3006] * 6)]),
                   synthetic_record('C', [('c1', [0, 0, 1] * 2, [1] * 6)]),
                   synthetic_record('D', [('c1', [4990, 5000, 5010] * 2, [4990] * 6)]),
                   synthetic_record('E', [('c1', [9990, 10000, 10010] * 2, [10000] * 6)]),
                   synthetic_record('F', [('c1', [1990, 2000, 2010] * 2, [2002] * 6)])]
        # d sorted -10, 0, 1, 2, 2, 4; shares -0.2%, 0%, 0.1%, 0.4%, 0.5%
        self.assertEqual(chain.hb_check(None, records, {})['sign_test']['shifts'], {
            'files': [{'module': 'A', 'd': 4, 'median_off': 1000, 'share': 4 / 1000},
                      {'module': 'B', 'd': 2, 'median_off': 400, 'share': 2 / 400},
                      {'module': 'C', 'd': 1, 'median_off': 0, 'share': None},
                      {'module': 'D', 'd': -10, 'median_off': 5000, 'share': -10 / 5000},
                      {'module': 'E', 'd': 0, 'median_off': 10000, 'share': 0},
                      {'module': 'F', 'd': 2, 'median_off': 2000, 'share': 2 / 2000}],
            'd': {'quartiles': [0.25, 1.5, 2], 'max': 4},
            'share': {'quartiles': [0, 2 / 2000, 4 / 1000], 'max': 2 / 400},
            'above_mark': {'mark': 0.001, 'files': 2, 'of': 5, 'share': 2 / 5}})
        self.assertEqual(chain.hb_check(None, records[:1], {})['sign_test']['shifts']['d'],
                         {'quartiles': [4, 4, 4], 'max': 4})
        self.assertEqual(chain.hb_check(None, [probe_record()], {})['sign_test']['shifts'],
                         {'files': [], 'd': {'quartiles': None, 'max': None}, 'share': {'quartiles': None, 'max': None},
                          'above_mark': {'mark': 0.001, 'files': 0, 'of': 0, 'share': None}})
        self.hbcheck(self.fork_dir(*records, probe_record()))
        self.assertIn('file shifts: d quartiles 0.25, 1.5, 2, largest 4; share quartiles 0%, 0.1%, 0.4%, largest '
                      '0.5%; 2 of 5 files above 0.1%', self.output)

    def test_probe_of_classes_a_row_by_its_hbprobe_label(self):
        self.assertEqual(chain.probe_of('hbprobe.kind.simp'), ('kind.simp', False))
        self.assertEqual(chain.probe_of('hbprobe.site.read-states'), ('site.read-states', False))
        self.assertEqual(chain.probe_of('hbprobe.site.«read-states».simp'), ('site.read-states.simp', False))
        self.assertEqual(chain.probe_of('hbprobe.«control».hbprobe.site.read-states.«simp»'),
                         ('site.read-states.simp', True))
        self.assertEqual(chain.probe_of('hbprobe.control.hbprobe.kind.body'), ('kind.body', True))
        self.assertEqual(chain.probe_of('hbprobe.control.base'), ('base', True))
        self.assertIsNone(chain.probe_of('Lean.Parser.Command.declaration'))
        self.assertIsNone(chain.probe_of('hbprobeX.kind.simp'))
        for bad in ('hbprobe.kind.bodies', 'hbprobe.site', 'hbprobe.site.readStates', 'hbprobe.site.read-states.a.b',
                    'hbprobe.base', 'hbprobe.control.other', 'hbprobe.control.kind.simp',
                    'hbprobe.control.hbprobe.base', 'hbprobe.control.hbprobe.kind.bodies'):
            with self.subTest(command=bad), self.assertRaises(chain.Refusal):
                chain.probe_of(bad)

    def test_each_kind_of_read_needs_its_exact_kind_probe_and_body_only_where_a_record_holds_body_reads(self):
        check = chain.hb_check([probe_record()], [], {})
        self.assertEqual(check['coverage'], {'simp': 'heartbeatReportProbe hbprobe.kind.simp',
                                             'grind': 'heartbeatReportProbe hbprobe.kind.grind',
                                             'inst': 'heartbeatReportProbe hbprobe.kind.inst', 'body': 'not recorded'})
        self.assertEqual([line for line in check['failures'] if 'hbprobe.kind' in line], [])
        without_grind = [c for c in PROBES if 'grind' not in c[0]]
        check = chain.hb_check([probe_record(without_grind)], [], {})
        self.assertIsNone(check['coverage']['grind'])
        self.assertEqual([line for line in check['failures'] if 'hbprobe.kind' in line],
                         ['no exact hbprobe.kind.grind command'])
        check = chain.hb_check([probe_record()], [synthetic_record('M', [('c', [1], [1])], body_reads=True)], {})
        self.assertIsNone(check['coverage']['body'])
        self.assertEqual([line for line in check['failures'] if 'hbprobe.kind' in line],
                         ['no exact hbprobe.kind.body command'])
        body = PROBES + [('hbprobe.kind.body', [5], [5]), ('hbprobe.control.hbprobe.kind.body', [5], [6])]
        check = chain.hb_check([probe_record(body, body_reads=True)], [], {})
        self.assertEqual((check['coverage']['body'], check['failures']),
                         ('heartbeatReportProbe hbprobe.kind.body', []))

    def test_coverage_reads_unknown_where_the_fork_half_has_no_kind_or_site_probe(self):
        base = synthetic_record('BaseControlOnly', [('hbprobe.control.base', [50], [51])])
        check = chain.hb_check([base], balanced_records(), {})
        self.assertEqual((check['coverage'], check['failures']), ('UNKNOWN', []))
        self.assertTrue(any('coverage' in line for line in check['unknown']), check['unknown'])
        self.assertNotIn('coverage', chain.hb_check(None, balanced_records(), {}))

    def fork_dir(self, *records, commit=FORK_COMMIT, sha=TOOLCHAIN_SHA, forced_block=None):
        fork = self.tmp / f'fork-{len(list(self.tmp.iterdir()))}'
        fork.mkdir(parents=True)
        half = {**hb_half(*records, commit=commit, sha=sha), 'forced': forced_block or forced_half()}
        (fork / 'heartbeats.json').write_text(json.dumps(half))
        return fork

    def test_the_forced_reservation_failure_passes_only_equal_compiles_that_name_it_and_reports_the_fallback(self):
        figures, failures = chain.hb_forced(forced_half())
        self.assertEqual((figures['result'], failures), ('pass', []))
        self.assertTrue(figures['fallback_unequal'])
        # an exact command 1 heartbeat more with recording through twelve compiles
        off_by_one = probe_record([(name, off * 12, off * 12) for name, off, _ in PROBES[1:]]
                                  + [('hbprobe.kind.simp', [100] * 12, [101] * 12)])
        figures, failures = chain.hb_forced(forced_half(built=[forced(off_by_one)]))
        self.assertEqual([(r['command'], r['verdict']) for r in figures['built_unequal']],
                         [('hbprobe.kind.simp', 'fail')])
        self.assertEqual(failures, ["with the reservation forced to fail, recording changes "
                                    "['heartbeatReportProbe hbprobe.kind.simp']"])
        # a usage record that does not name the failed reservation
        equal = probe_record([(name, off, off) for name, off, _ in PROBES])
        figures, failures = chain.hb_forced(forced_half(built=[forced(equal, failure=None)]))
        self.assertEqual(failures, ['with the reservation forced to fail, a usage record does not name it: '
                                    "['heartbeatReportProbe compile 1']"])
        # a fallback on the compile's heap that also equals recording off, or differs in its controls alone, is
        # reported: the compile-heap plant is the case that must fail
        twins = probe_record([(name, off * 12, [v + 1 for v in off * 12] if 'control' in name else off * 12)
                              for name, off, _ in PROBES])
        controls = sum(1 for name, _, _ in PROBES if 'control' in name)
        for fallback, shift in ((equal, 0), (twins, 1)):
            with self.subTest(shift=shift):
                figures, failures = chain.hb_forced(forced_half(fallback=[forced(fallback)]))
                self.assertEqual((figures['result'], failures, figures['fallback_unequal']), ('pass', [], []))
                self.assertEqual(figures['fallback_control_shifts'], [shift] * controls)
        # forkhb without --forced-reservation-failure: c-heartbeats cannot pass
        fork = self.fork_dir(*balanced_records(), probe_record())
        half = json.loads((fork / 'heartbeats.json').read_text())
        del half['forced']
        (fork / 'heartbeats.json').write_text(json.dumps(half))
        code, check = self.hbcheck(fork)
        self.assertEqual((code, check['forced']), (1, {'result': 'UNKNOWN'}), self.output)
        self.assertIn('the forced reservation failure did not run (forkhb --forced-reservation-failure)',
                      check['failures'])

    def test_the_compile_heap_plant_is_caught_only_where_recording_moves_a_row_but_the_controls(self):
        figures, failures, unknown = chain.hb_heap_plant(forced_half())
        self.assertEqual((figures['result'], failures, unknown), ('caught', [], []))
        equal = probe_record([(name, off * 12, off * 12) for name, off, _ in PROBES])
        twins = probe_record([(name, off * 12, [v + 1 for v in off * 12] if 'control' in name else off * 12)
                              for name, off, _ in PROBES])
        for plant in (equal, twins):
            with self.subTest(plant=plant['commands'][1]['with'][:1]):
                figures, failures, unknown = chain.hb_heap_plant(forced_half(compile_heap=[plant]))
                self.assertEqual((figures['result'], unknown), ('not caught', []))
                self.assertEqual(failures, ["with the recorders on the compile's heap, recording changes no row but "
                                            'the controls'])
        # forkhb without --compile-heap-plant: c-heartbeats reads UNKNOWN
        block = forced_half()
        del block['compile_heap']
        code, check = self.hbcheck(self.fork_dir(*balanced_records(), probe_record(), forced_block=block))
        self.assertEqual((code, check['compile_heap']), (3, {'result': 'UNKNOWN'}), self.output)
        self.assertIn('the compile-heap plant did not run (forkhb --compile-heap-plant)', check['unknown'])

    def test_the_pre_fix_recorder_is_caught_only_where_recording_moves_a_row_but_the_controls(self):
        figures, failures, unknown = chain.hb_pre_fix(forced_half())
        self.assertEqual((figures['result'], failures, unknown), ('caught', [], []))
        twins = probe_record([(name, off * 12, [v + 1 for v in off * 12] if 'control' in name else off * 12)
                              for name, off, _ in PROBES])
        figures, failures, unknown = chain.hb_pre_fix(forced_half(pre_fix=[forced(twins)]))
        self.assertEqual((figures['result'], failures, unknown), ('not caught', [
            'with the reservation forced to fail and the pre-fix recorder, recording changes no row but the controls'],
            []))
        code, check = self.hbcheck(self.fork_dir(*balanced_records(), probe_record(),
                                                 forced_block=forced_half(pre_fix=[forced(twins)])))
        self.assertEqual((code, check['pre_fix']['result']), (1, 'not caught'), self.output)
        # forkhb without --pre-fix-recorder: c-heartbeats reads UNKNOWN
        block = forced_half()
        del block['pre_fix']
        code, check = self.hbcheck(self.fork_dir(*balanced_records(), probe_record(), forced_block=block))
        self.assertEqual((code, check['pre_fix']), (3, {'result': 'UNKNOWN'}), self.output)
        self.assertIn('the pre-fix recorder did not run (forkhb --pre-fix-recorder)', check['unknown'])

    def run_dir(self, *records):
        run = self.tmp / 'run'
        run.mkdir()
        (run / 'heartbeats.json').write_text(json.dumps(hb_stored(*records)))
        return run

    def hbcheck(self, *argv):
        out = self.tmp / 'hbcheck.json'
        if out.exists():
            out.unlink()
        code = self.main('hbcheck', *argv, '--out', out)
        return code, json.loads(out.read_text()) if out.exists() else None

    def test_hbcheck_judges_the_fork_half_and_a_run_together(self):
        fork = self.fork_dir(*(noise_record(job, test) for job, test in NOISE_TESTS), probe_record())
        run = self.run_dir(*balanced_records())
        code, check = self.hbcheck(fork, run)
        self.assertEqual(code, 0, self.output)
        # one median d per file: grind_10160's -22, the three grind_10317's 80, 165 and 72.5, the 10 balanced files' +1
        # and -1 by turns
        self.assertEqual({k: check['sign_test'][k] for k in ('noisy', 'files', 'n', 'k', 'p', 'result')},
                         {'noisy': 21, 'files': 14, 'n': 14, 'k': 8,
                          'p': sum(math.comb(14, i) for i in range(8, 15)) / 2 ** 14, 'result': 'pass'})
        noisy = {(r['module'], r['position']): (r['without'], r['with'], r['d']) for r in check['noisy']}
        self.assertEqual(noisy[('hb-noise5-v8dkb/grind_10317', '18:0')],
                         ([597051, 596934, 596980] * 2, [597087, 597019, 596975] * 2, 39))
        self.assertEqual(check['coverage']['grind'], 'heartbeatReportProbe hbprobe.kind.grind')
        self.assertEqual({name: plant['result'] for name, plant in check['plants'].items()},
                         {'bound': 'caught', 'five_of_six': 'caught', 'two_values': 'caught', 'sign_test': 'caught'})
        # the fork half's real rows alone are 4 files: too few for the sign test and its planted control
        code, check = self.hbcheck(fork)
        self.assertEqual(code, 3, self.output)
        self.assertEqual({k: check['sign_test'][k] for k in ('files', 'n', 'k', 'p', 'result')},
                         {'files': 4, 'n': 4, 'k': 3, 'p': 5 / 16, 'result': 'UNKNOWN'})
        self.assertEqual(check['plants']['sign_test']['result'], 'UNKNOWN')

    def test_hbcheck_over_fewer_than_10_files_with_a_median_d_not_0_reads_unknown(self):
        code, check = self.hbcheck(self.fork_dir(*balanced_records(9), probe_record()))
        self.assertEqual(code, 3, self.output)
        self.assertEqual((check['sign_test']['n'], check['sign_test']['result'], check['plants']['sign_test']['result'],
                          check['plants']['bound']['result']), (9, 'UNKNOWN', 'UNKNOWN', 'caught'))
        self.assertIn('fewer than 10 files', self.output)

    def test_hbcheck_refuses_halves_of_another_fork_commit_or_toolchain_or_a_fork_half_that_names_none(self):
        run = self.run_dir(*balanced_records())
        for half, why in ((dict(commit='0' * 40), '0' * 40), (dict(sha='0' * 64), '0' * 64),
                          (dict(commit=None, sha=None), 'names no fork commit')):
            with self.subTest(**half):
                code, check = self.hbcheck(self.fork_dir(probe_record(), **half), run)
                self.assertEqual((code, check), (2, None))
                self.assertIn(why, self.output)
        code, check = self.hbcheck(self.fork_dir(*balanced_records(), probe_record(), commit=None, sha=None))
        self.assertEqual((code, check['fork_commit'], check['toolchain_sha256']), (0, None, None), self.output)

    def test_the_planted_controls_fail_hbcheck_where_a_rule_always_passes(self):
        fork = self.fork_dir(*(noise_record(job, test) for job, test in NOISE_TESTS), probe_record())
        run = self.run_dir(*balanced_records())
        hbcompare, sign_test = chain.hbcompare, chain.hb_sign_test

        def passing_bound(command, without, with_usage, complete=True):
            verdict = hbcompare(command, without, with_usage, complete)
            return {**verdict, 'verdict': 'noisy'} if 'd' in verdict else verdict
        with mock.patch.object(chain, 'hbcompare', passing_bound):
            code, check = self.hbcheck(fork, run)
        self.assertEqual(code, 1, self.output)
        self.assertEqual({name: plant['result'] for name, plant in check['plants'].items()},
                         {'bound': 'not caught', 'five_of_six': 'not caught', 'two_values': 'not caught',
                          'sign_test': 'caught'})
        with mock.patch.object(chain, 'hb_sign_test', lambda rows: {**sign_test(rows), 'result': 'pass'}):
            code, check = self.hbcheck(fork, run)
        self.assertEqual(code, 1, self.output)
        self.assertEqual({name: plant['result'] for name, plant in check['plants'].items()},
                         {'bound': 'caught', 'five_of_six': 'caught', 'two_values': 'caught',
                          'sign_test': 'not caught'})

    def test_the_planted_commands_of_x_take_the_largest_exact_value_and_fail_a_bound_of_half_a_percent(self):
        fork = self.fork_dir(synthetic_record('Big', [('big', [10000], [10000])]), *balanced_records(),
                             probe_record())
        code, check = self.hbcheck(fork)
        self.assertEqual(code, 0, self.output)
        five, two = check['plants']['five_of_six'], check['plants']['two_values']
        self.assertEqual((five['module'], five['command'], five['x']), ('Big', 'big', 10000))
        self.assertEqual([(c['k'], c['verdict'], c['d'], c['bound']) for c in five['cases']],
                         [(2, 'fail', 2, 1), (50, 'fail', 50, 1)])
        self.assertEqual([(c['compiles'], c['verdict'], c['d'], c['bound']) for c in two['cases']],
                         [(n, 'fail', 3, 2) for n in (6, 12, 18, 24, 30)])
        # a bound that also allows 0.5% of the median without recording passes both
        split = chain.hb_split

        def half_percent(without, with_usage):
            verdict, share = split(without, with_usage), statistics.median(without) / 200
            if 'd' in verdict and abs(verdict['d']) <= share:
                return {'verdict': 'noisy', 'd': verdict['d'], 'bound': share}
            return verdict
        with mock.patch.object(chain, 'hb_split', half_percent):
            code, check = self.hbcheck(fork)
        self.assertEqual(code, 1, self.output)
        self.assertEqual(check['failures'], [
            'the planted command of 10000 without recording and 10000 + k in five of six compiles with it passes '
            'hbcompare for k 2, 50',
            'the planted command of 10000 and 10000 + 1 without recording and 10000 + 3 and 10000 + 4 with it '
            'passes hbcompare at 6, 12, 18, 24, 30 compiles'])
        # no exact command of 400 heartbeats or more: X is 400, where 0.5% of X is 2
        small = [c for c in PROBES if 'read-states' not in c[0]]
        code, check = self.hbcheck(self.fork_dir(*balanced_records(), probe_record(small)))
        self.assertEqual(code, 0, self.output)
        five = check['plants']['five_of_six']
        self.assertEqual((five['module'], five['x'], [(c['k'], c['result']) for c in five['cases']]),
                         (None, 400, [(2, 'caught'), (2, 'caught')]))

    def test_the_planted_sign_test_control_shifts_a_command_of_no_spread_by_1(self):
        # ten files of one command, 100 in each compile without recording and 99, 100 or 101 with it (d 0); shifted by
        # 1 heartbeat, each file's median d is 1
        records = [synthetic_record(f'F{i}', [('c', [100] * 6, [99, 100, 100, 100, 100, 101])]) for i in range(10)]
        check = chain.hb_check(None, records, {})
        self.assertEqual({k: check['sign_test'][k] for k in ('noisy', 'files', 'n', 'result')},
                         {'noisy': 10, 'files': 10, 'n': 0, 'result': 'UNKNOWN'})
        self.assertEqual({k: check['plants']['sign_test'][k] for k in ('files', 'n', 'k', 'p', 'result')},
                         {'files': 10, 'n': 10, 'k': 10, 'p': 1 / 1024, 'result': 'caught'})

    def test_hbcheck_takes_an_exception_by_module_and_command(self):
        failing = synthetic_record('E', [('c', [10] * 12, [10] * 12), ('d', [10] * 12, [11] * 12)])
        fork = self.fork_dir(failing, probe_record())
        run = self.run_dir(*balanced_records())
        code, check = self.hbcheck(fork, run)
        self.assertEqual(code, 1, self.output)
        self.assertEqual([(r['module'], r['command'], r['exception']) for r in check['differ']], [('E', 'd', None)])
        exceptions = self.tmp / 'exceptions.json'
        exceptions.write_text(json.dumps({'heartbeats': [
            {'module': 'E', 'command': 'd', 'exception': 'the heartbeat probe control'}]}))
        code, check = self.hbcheck(fork, run, '--exceptions', exceptions)
        self.assertEqual(code, 0, self.output)
        self.assertEqual(check['differ'][0]['exception'], 'the heartbeat probe control')
        for entry in ({'module': 'E', 'exception': 'no command'}, {'module': 'E', 'command': 'd', 'exception': 1}, 'E'):
            with self.subTest(entry=entry):
                exceptions.write_text(json.dumps({'heartbeats': [entry]}))
                self.assertEqual(self.hbcheck(fork, run, '--exceptions', exceptions), (2, None))
                self.assertIn('--exceptions heartbeats entry', self.output)


# Stands in for a stage1 tree's bin/lean: each compile of a test writes its row values from FAKE_LEAN_VALUES
# ({test: {command: [values without recording, values with it]}}) and logs its argument vector to
# FAKE_LEAN_LOG/<test>.jsonl. A test with no rows fails its compile; a None value writes the report (reading 0) and
# fails the compile; 'no report' exits 0 without one.
FAKE_LEAN = '''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
args = sys.argv[1:]
test = next(a for a in args if a.endswith('.lean'))
side = 1 if any(a.startswith('--usage=') for a in args) else 0
# the recorder heap's reservation forced to fail: recording off, unless its old fallback keeps it on, 3 more
forced = os.environ.get('LEAN_USAGE_HEAP_RESERVE_TEST')
shared = os.environ.get('LEAN_USAGE_HEAP_SHARED_FALLBACK_TEST') == '1'
# the compile-heap plant: the recorders on the compile's heap, 2 more with recording
heap = os.environ.get('LEAN_USAGE_HEAP_COMPILE_HEAP_TEST') == '1'
log = Path(os.environ['FAKE_LEAN_LOG']) / (test + '.jsonl')
calls = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
n = sum(1 for c in calls if c['side'] == side)
with log.open('a') as f:
    f.write(json.dumps({'side': side, 'argv': args, 'cwd': os.getcwd(),
                        'report': os.environ.get('LEAN_HEARTBEAT_REPORT'), 'forced': forced, 'shared': shared,
                        'heap': heap}) + '\\n')
rows = json.loads(os.environ['FAKE_LEAN_VALUES']).get(test) or {}
if not rows:
    sys.exit(1)
used = {name: values[0 if forced and not shared else side][n] for name, values in rows.items()}
if side and forced and shared:
    used = {name: value + 3 for name, value in used.items()}
if side and heap:
    used = {name: value + 2 for name, value in used.items()}
if 'no report' in used.values():
    sys.exit(0)
olean = Path(args[args.index('-o') + 1])
olean.with_suffix('.hbreport').write_text('# heartbeat-report v1 module=elab thrown=0 kernel_thrown=0\\n' + ''.join(
    f'{line}:0\\t{name}\\t{value or 0}\\t200000\\t0\\n' for line, (name, value) in enumerate(used.items(), 1)))
if side:
    olean.with_suffix('.bodyreads').write_text('Seed.f\\n' if test == 'exact.lean' else '')
    Path(next(a for a in args if a.startswith('--usage='))[len('--usage='):]).write_text(json.dumps(
        {'recorderHeapFailure': 'recorder heap not reserved: 12' if forced else None}))
sys.exit(1 if None in used.values() else 0)
'''
FAKE_VALUES = {'noisy.lean': {'c': [[100, 104, 101] * 2, [102] * 6]}, 'exact.lean': {'c': [[50], [50]]},
               'broken.lean': {}, 'flaky.lean': {'c': [[10], [None]]}, 'silent.lean': {'c': [[10], ['no report']]},
               'heartbeatReportExtra.lean': {'hbprobe.control.base': [[10], [11]]}}


def stage1_tree(root):
    """A stage1 tree whose bin/lean is FAKE_LEAN."""
    (root / 'bin').mkdir(parents=True)
    (root / 'bin/lean').write_text(FAKE_LEAN)
    (root / 'bin/lean').chmod(0o755)
    return root


class ForkHbTest(Case):
    """forkhb over a tests directory of stand-in elab tests, with the build's tests/with_stage1_test_env.sh made from
    tests/with_env.sh.in and tests/util.sh as the build makes it, its PATH naming the stand-in stage1 tree."""

    def setUp(self):
        super().setUp()
        self.tests = self.tmp / 'tests'
        self.elab = self.tests / 'elab'
        self.elab.mkdir(parents=True)
        for test in (*FAKE_VALUES, 'unlisted.lean'):
            (self.elab / test).write_text('-- a stand-in test\n')
        (self.elab / 'exact.lean.init.sh').write_text("TEST_LEAN_ARGS=(-DmaxHeartbeats=400 'two words')\n")
        for hook in ('before', 'after'):
            (self.elab / f'exact.lean.{hook}.sh').write_text(f'echo {hook} >> "$FAKE_LEAN_LOG/exact.lean.hooks"\n')
        shutil.copy(REPO / 'tests/util.sh', self.tests / 'util.sh')
        self.stage1 = stage1_tree(self.tmp / 'stage1')
        (self.tests / 'with_stage1_test_env.sh').write_text((REPO / 'tests/with_env.sh.in').read_text().replace(
            '${TEST_VARS}', f"TEST_DIR='{self.tests}' PATH='{self.stage1 / 'bin'}':\"$PATH\""))
        self.logs = self.tmp / 'lean-logs'
        self.logs.mkdir()
        self.out = self.tmp / 'heartbeats' / 'implementer' / FORK_COMMIT / TOOLCHAIN_SHA
        for patcher in (mock.patch.object(chain, 'TESTS_DIR', self.tests), mock.patch.dict(
                os.environ, FAKE_LEAN_LOG=str(self.logs), FAKE_LEAN_VALUES=json.dumps(FAKE_VALUES))):
            patcher.start()
            self.addCleanup(patcher.stop)

    def calls(self, test):
        log = self.logs / f'{test}.jsonl'
        return [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []

    def forkhb(self, tests, *extra, stage1=None):
        return self.main('forkhb', '--stage1', stage1 or self.stage1, '--tests', tests, '--out', self.out, *extra)

    def test_forkhb_compiles_each_test_in_the_stage1_test_environment_on_the_schedule(self):
        listed = self.tmp / 'tests.txt'
        listed.write_text('noisy.lean\nexact.lean\nbroken.lean\n')
        self.assertEqual(self.forkhb(f'@{listed}', '--commit', FORK_COMMIT, '--sha256', TOOLCHAIN_SHA), 0,
                         self.output)
        self.assertIn('forkhb: compared 3, skipped 1, failed 0', self.output)
        stored = json.loads((self.out / 'heartbeats.json').read_text())
        self.assertEqual((stored['format'], stored['fork_commit'], stored['toolchain_sha256'], stored['skipped']),
                         (chain.HB_FORMAT, FORK_COMMIT, TOOLCHAIN_SHA, ['broken.lean']))
        records = {r['module']: r for r in stored['values']}
        self.assertEqual({module: (r['compiles'], r['body_reads']) for module, r in records.items()},
                         {'noisy': (6, False), 'exact': (1, True), 'heartbeatReportExtra': (1, False)})
        self.assertTrue(all(isinstance(r['seconds'], float) and r['seconds'] > 0 for r in records.values()), records)
        self.assertEqual((records['noisy']['commands'][0]['without'], records['noisy']['commands'][0]['with']),
                         ([100, 104, 101] * 2, [102] * 6))
        self.assertEqual(([c['side'] for c in self.calls('broken.lean')], self.calls('unlisted.lean')), ([0], []))
        exact = self.calls('exact.lean')
        self.assertEqual([c['side'] for c in exact], [0, 1])
        for call in exact:
            self.assertEqual(call['argv'][:8], ['--root=..', '-DprintMessageEndPos=true', '-Dlinter.all=false',
                                                '-DElab.inServer=true', '-Dcompiler.postponeCompile=false',
                                                '-DmaxHeartbeats=400', 'two words', 'exact.lean'])
            self.assertEqual((call['argv'][8], call['argv'][10]), ('-o', '-DElab.async=false'))
            self.assertEqual((Path(call['cwd']).resolve(), call['report']), (self.elab.resolve(), '1'))
        # the sides differ in recording alone: argument vectors of the same lengths, the one without recording padded
        off, on = (c['argv'] for c in exact)
        self.assertEqual(on[11:], [f'--usage={Path(on[9]).with_suffix(".usage")}'])
        self.assertEqual(off[11].rstrip('/'), '--root=..')
        self.assertEqual([len(a) for a in off], [len(a) for a in on])
        self.assertEqual((self.logs / 'exact.lean.hooks').read_text().split(), ['before', 'after'] * 2)

    def test_forkhb_forces_the_reservation_failure_on_both_sides_of_each_half_and_hbcheck_judges_it(self):
        for test in chain.HB_FORCED_TESTS:
            (self.elab / test).write_text('-- a stand-in test\n')
        probe, *others = chain.HB_FORCED_TESTS
        values = {**FAKE_VALUES, probe: {'hbprobe.kind.simp': [[100] * 30, [100] * 30]},
                  **{test: {'c': [[500 + 10 * i] * 30] * 2} for i, test in enumerate(others)}}
        with mock.patch.dict(os.environ, FAKE_LEAN_VALUES=json.dumps(values)):
            self.assertEqual(self.forkhb('exact.lean', '--forced-reservation-failure'), 0, self.output)
        stored = json.loads((self.out / 'heartbeats.json').read_text())
        modules = [test[:-len('.lean')] for test in chain.HB_FORCED_TESTS]
        self.assertEqual({half: [(r['module'], r['compiles'], r['recorder_heap_failure']) for r in records]
                          for half, records in stored['forced'].items()}, {
            'built': [(module, 1, [chain.HB_RESERVATION_FAILURE]) for module in modules],
            'fallback': [(module, 12, [chain.HB_RESERVATION_FAILURE] * 12) for module in modules]})
        # each half's switches on both sides of each compile, the reservation size the one that fails
        calls = self.calls(others[0])
        self.assertEqual({(c['side'], c['forced'], c['shared']) for c in calls},
                         {(side, str(1 << 62), shared) for side in (0, 1) for shared in (False, True)})
        self.assertEqual(stored['values'][0]['module'], 'exact')
        self.assertNotIn('recorder_heap_failure', stored['values'][0])
        # the stand-in probe has no kind probes or controls, so only the forced block is judged here
        self.main('hbcheck', self.out, '--out', self.tmp / 'check.json')
        check = json.loads((self.tmp / 'check.json').read_text())
        self.assertEqual(check['forced']['result'], 'pass', self.output)
        self.assertEqual([line for line in check['failures'] if 'reservation' in line], [])

    def test_forkhb_compiles_the_compile_heap_plant_with_its_switch_on_both_sides_and_hbcheck_catches_it(self):
        plant = ('heartbeatReportProbe.lean', 'simpSInt.lean')
        for test in plant:
            (self.elab / test).write_text('-- a stand-in test\n')
        values = {**FAKE_VALUES, plant[0]: {'hbprobe.kind.simp': [[100] * 30, [100] * 30]},
                  plant[1]: {'c': [[500] * 30] * 2}}
        with mock.patch.dict(chain.HB_FORCED_HALVES, compile_heap=plant), \
                mock.patch.dict(os.environ, FAKE_LEAN_VALUES=json.dumps(values)):
            self.assertEqual(self.forkhb('exact.lean', '--compile-heap-plant'), 0, self.output)
        stored = json.loads((self.out / 'heartbeats.json').read_text())
        self.assertEqual({half: [r['module'] for r in records] for half, records in stored['forced'].items()},
                         {'compile_heap': ['heartbeatReportProbe', 'simpSInt']})
        self.assertEqual({(c['side'], c['heap'], c['forced']) for c in self.calls(plant[1])},
                         {(0, True, None), (1, True, None)})
        self.main('hbcheck', self.out, '--out', self.tmp / 'check.json')
        check = json.loads((self.tmp / 'check.json').read_text())
        self.assertEqual(check['compile_heap']['result'], 'caught', self.output)

    def test_forkhb_runs_the_pre_fix_recorder_with_all_three_switches_and_every_half_over_both_lists(self):
        forced_list, plant_list = ('heartbeatReportProbe.lean', 'simprocEval2.lean'), ('heartbeatReportProbe.lean',
                                                                                      'simpSInt.lean')
        for test in {*forced_list, *plant_list}:
            (self.elab / test).write_text('-- a stand-in test\n')
        # the stand-in lean counts each test's compiles across the four halves
        values = {**FAKE_VALUES, 'heartbeatReportProbe.lean': {'hbprobe.kind.simp': [[100] * 120] * 2},
                  'simprocEval2.lean': {'c': [[700] * 120] * 2}, 'simpSInt.lean': {'c': [[500] * 120] * 2}}
        with mock.patch.object(chain, 'HB_FORCED_TESTS', forced_list), \
                mock.patch.object(chain, 'HB_HEAP_PLANT_TESTS', plant_list), \
                mock.patch.dict(os.environ, FAKE_LEAN_VALUES=json.dumps(values)):
            self.assertEqual(self.forkhb('exact.lean', '--forced-reservation-failure', '--compile-heap-plant',
                                         '--pre-fix-recorder'), 0, self.output)
        stored = json.loads((self.out / 'heartbeats.json').read_text())
        both = ['heartbeatReportProbe', 'simpSInt', 'simprocEval2']
        self.assertEqual({half: sorted(r['module'] for r in records) for half, records in stored['forced'].items()},
                         {half: both for half in ('built', 'fallback', 'compile_heap', 'pre_fix')})
        self.assertIn({'side': 1, 'forced': str(1 << 62), 'shared': True, 'heap': True},
                      [{k: c[k] for k in ('side', 'forced', 'shared', 'heap')} for c in self.calls('simpSInt.lean')])
        # each half compiles in a copy of tests/elab of its own, named elab, so that a test's fixed-name scratch file
        # (sealedDataCensus.tmp) is not another half's
        cwds = {}
        for c in self.calls('simpSInt.lean'):
            cwds.setdefault((c['forced'], c['shared'], c['heap']), set()).add(Path(c['cwd']).resolve())
        self.assertEqual((len(cwds), {len(d) for d in cwds.values()}), (4, {1}), cwds)
        dirs = {d for half in cwds.values() for d in half}
        self.assertEqual((len(dirs), {d.name for d in dirs}), (4, {'elab'}), dirs)
        self.assertNotIn(self.elab.resolve(), dirs)
        self.main('hbcheck', self.out, '--out', self.tmp / 'check.json')
        check = json.loads((self.tmp / 'check.json').read_text())
        self.assertEqual((check['pre_fix']['result'], check['compile_heap']['result'], check['forced']['result']),
                         ('caught', 'caught', 'pass'), self.output)

    def test_forkhb_without_a_commit_and_sha_stores_none_and_refuses_one_of_them_alone(self):
        self.assertEqual(self.forkhb('exact.lean'), 0, self.output)
        stored = json.loads((self.out / 'heartbeats.json').read_text())
        self.assertEqual((stored['fork_commit'], stored['toolchain_sha256']), (None, None))
        for flag, value in (('--commit', FORK_COMMIT), ('--sha256', TOOLCHAIN_SHA)):
            with self.subTest(flag=flag):
                self.assertEqual(self.forkhb('exact.lean', flag, value), 2)
                self.assertIn('--commit and --sha256', self.output)

    def test_forkhb_refuses_without_the_stage1_test_environment_or_where_its_lean_is_another(self):
        self.assertEqual(self.forkhb('exact.lean', stage1=stage1_tree(self.tmp / 'other-stage1')), 2)
        self.assertIn('other-stage1', self.output)
        (self.tests / 'with_stage1_test_env.sh').unlink()
        self.assertEqual(self.forkhb('exact.lean'), 2)
        self.assertIn('with_stage1_test_env.sh', self.output)
        self.assertEqual(self.calls('exact.lean'), [])

    def test_a_compile_after_the_first_that_fails_or_writes_no_report_fails_forkhb_and_stores_nothing(self):
        self.assertEqual(self.forkhb('flaky.lean,silent.lean'), 1, self.output)
        self.assertIn('forkhb: compared 1, skipped 0, failed 2', self.output)
        failures = sorted(line for line in self.output.splitlines() if line.startswith('FAIL: '))
        self.assertEqual([line.split(':')[1].strip() for line in failures], ['flaky.lean', 'silent.lean'])
        self.assertIn('exited 1', failures[0])
        self.assertIn('no .hbreport', failures[1])
        self.assertFalse(self.out.exists())
        self.assertEqual(self.forkhb('missing.lean'), 2)


CAPTURE4 = FIXTURES / 'capture-9eaf71a2'


def records_tar(usages, out):
    """A records.tar.zst holding each module's `.usage` loose, as a build directory lays it out."""
    src = out.parent / (out.name + '.src')
    for module, usage in usages.items():
        path = src / '.lake/build/lib/lean' / (module.replace('.', '/') + '.usage')
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(usage))
    return tar_zst(src, out)


class AgreeTest(Case):
    """`agree` on the DR-2 capture: Reader compiles at the simp set's whole read, Other is kept, BodyReaderS at a used
    constant whose body alone changed, TableReaderA at the closure's table part."""

    def setUp(self):
        super().setUp()
        self.replay = self.tmp / 'analysis'
        self.replay.mkdir()
        (self.replay / 'replay.py').write_text('# the ported replay\n')
        patcher = mock.patch.object(chain, 'REPLAY_SHA256', sha256(self.replay / 'replay.py'))
        patcher.start()
        self.addCleanup(patcher.stop)
        for phase in ('base', 'fresh', 'arm-all'):
            d = self.store.phase('R1', phase, records=(CAPTURE4 / f'{phase}.decisions.jsonl').read_text(),
                                 times=(CAPTURE4 / f'{phase}.module-times.tsv').read_text(),
                                 **(ARM_EXTRA if phase == 'arm-all' else {}))
            if phase != 'arm-all':
                records_tar(json.loads((CAPTURE4 / f'{phase}.usage.json').read_text()), d / 'records.tar.zst')

    def agree(self, module, *extra):
        return self.main('agree', '--replay', self.replay, '--module', module, '--work', self.store.root, *extra)

    def test_agree_passes_on_equal_verdicts(self):
        for module in ('Reader', 'Other', 'BodyReaderS', 'BodyReaderU', 'TableReaderA', 'Seed'):
            with self.subTest(module=module):
                self.assertEqual(self.agree(module), 0, self.output)
                self.assertTrue(json.loads(self.output)['agree'])
        self.agree('Reader')
        replay = json.loads(self.output)['replay']
        self.assertEqual((replay['rule'], replay['extension'], replay['key']), ('read-states', SIMP, 'simp'))

    def test_agree_exits_1_on_a_keep_against_a_compile(self):
        arm = self.store.dir('R1', 'arm-all') / 'decisions.jsonl'
        lines = [json.loads(line) for line in arm.read_text().splitlines()]
        lines = [r for r in lines if r['module'] != ['Reader']] + kept('Reader', version=4)
        arm.write_text(jsonl(lines))
        self.assertEqual(self.agree('Reader'), 1, self.output)
        self.assertEqual(json.loads(self.output)['harness'], 'keep')

    def test_agree_refuses_another_replay(self):
        (self.replay / 'replay.py').write_text('# another replay\n')
        self.assertEqual(self.agree('Reader'), 2)
        self.assertIn('is not the replay this harness ports', self.output)

    def test_agree_reads_only_the_records_of_the_modules_import_closure(self):
        # TableReaderB imports TableSeed alone, so it is outside Reader's closure (Reader imports Seed)
        for phase in ('base', 'fresh'):
            d = self.store.dir('R1', phase)
            usages = json.loads((CAPTURE4 / f'{phase}.usage.json').read_text())
            src = records_tar(usages, d / 'records.tar.zst').parent / 'records.tar.zst.src'
            (src / '.lake/build/lib/lean/TableReaderB.usage').write_text('not JSON')
            tar_zst(src, d / 'records.tar.zst')
        self.assertEqual(self.agree('Reader'), 0, self.output)
        self.assertEqual(self.agree('TableReaderB'), 2)
        self.assertIn('TableReaderB.usage is not a usage record', self.output)

    def test_the_anonymous_name_of_a_usage_record_reads_as_the_empty_name(self):
        # usage records name the root namespace `[]`, as run 50037287061's do
        for phase in ('base', 'fresh'):
            usages = json.loads((CAPTURE4 / f'{phase}.usage.json').read_text())
            for usage in usages.values():
                usage['readScopes'] = [*usage.get('readScopes', []), [[], ['Foo']]]
                usage['extScopes'] = [*usage.get('extScopes', []), [[], ['Foo'], 'd']]
            records_tar(usages, self.store.dir('R1', phase) / 'records.tar.zst')
        for module in ('Reader', 'Other'):
            with self.subTest(module=module):
                self.assertEqual(self.agree(module), 0, self.output)
        usage = chain.replay_extract({'readScopes': [[[], ['Foo']]], 'extScopes': [[[], ['Foo'], 'd']]})
        self.assertEqual((usage['readScopes'], usage['extScopes']), ([('', 'Foo')], {('', 'Foo'): 'd'}))
        for bad in ([''], [None], 'Foo'):
            with self.subTest(name=bad), self.assertRaises(chain.Refusal):
                chain.replay_extract({'readScopes': [[bad, ['Foo']]]})
        with self.assertRaises(chain.Refusal):
            chain.parse_records(jsonl([{**terminal('M', 'compiled'), 'module': []}]))


class PackageStateTest(Case):
    def test_the_arm_keeps_the_build_state_of_path_and_git_dependencies(self):
        tree = self.tmp / 'tree'
        builds = {'.lake/build': 'Top', 'vendor/sail/.lake/build': 'Sail.Base', '.lake/packages/iris/.lake/build': 'Iris'}
        for build, module in builds.items():
            stem = module.replace('.', '/')
            for path, data in ((f'lib/lean/{stem}.olean', module.encode()), (f'lib/lean/{stem}.usage', b'{}'),
                               (f'ir/{stem}.c', b'c')):
                (tree / build / path).parent.mkdir(parents=True, exist_ok=True)
                (tree / build / path).write_bytes(data)
        for source in ('Top.lean', 'vendor/sail/Sail/Base.lean', '.lake/packages/iris/Iris.lean', 'lakefile.lean'):
            (tree / source).parent.mkdir(parents=True, exist_ok=True)
            (tree / source).write_text('-- base\n')
        chain.clear_sources(tree)
        left = sorted(str(p.relative_to(tree)) for p in tree.rglob('*') if p.is_file())
        self.assertEqual(left, sorted([f'{b}/{p}' for b, m in builds.items() for p in (
            f'lib/lean/{m.replace(".", "/")}.olean', f'lib/lean/{m.replace(".", "/")}.usage',
            f'ir/{m.replace(".", "/")}.c')] + ['.lake/packages/iris/Iris.lean']))
        outputs = chain.collect_outputs(tree)
        self.assertEqual(sorted(outputs), ['Iris', 'Sail.Base', 'Top'])
        self.assertEqual(outputs['Sail.Base']['olean'], hashlib.sha256(b'Sail.Base').hexdigest())
        self.assertEqual(outputs['Sail.Base']['c'], hashlib.sha256(b'c').hexdigest())
        chain.pack_records(tree, self.tmp / 'records.tar.zst')
        self.assertEqual(sorted(chain.usages_from_records(self.tmp / 'records.tar.zst')), ['Iris', 'Sail.Base', 'Top'])


class GateRunTest(Case):
    def setUp(self):
        super().setUp()
        self.trees = 0

    def archive(self, files=None):
        """A head archive: the fixture project's head, or a tree of FILES."""
        tree = self.tmp / f'tree-{self.trees}'
        self.trees += 1
        if files is None:
            shutil.copytree(PROJECT / 'head', tree)
        else:
            tree.mkdir()
            for name, text in files.items():
                (tree / name).write_text(text)
        archive = tar_zst(tree, self.tmp / f'{tree.name}.tar.zst')
        return f'{HEAD}={archive}#{sha256(archive)}'

    def gate_run(self, verdicts, *extra, whatran=FIXTURES / 'gate-run-whatran.jsonl', source=None):
        out = self.tmp / 'gate-run.json'
        if out.exists():
            out.unlink()
        code = self.main('gate-run', '--verdicts', verdicts, '--whatran', whatran, '--source-archive',
                         source or self.archive(), '--head', HEAD, '--out', out, '--work', self.tmp / 'gw', *extra)
        return code, (json.loads(out.read_text()) if out.exists() else None)

    def test_gate_run_on_the_measure_py_fixture(self):
        code, out = self.gate_run(FIXTURES / 'gate-run-measure.json')
        self.assertEqual(code, 0, self.output)
        self.assertEqual((out['path'], out['chain_seconds']), (['Seed', 'Reader'], 5.0))
        self.assertEqual(out['compiled'], ['Reader', 'ReaderMod', 'Seed', 'SeedMod'])
        self.assertEqual(out['kept'], ['Other'])
        rows = {(r['rule'], r['extension'], r['cause'], r['key']):
                (r['modules'], r['seconds'], r['chain_modules'], r['chain_seconds']) for r in out['reasons']}
        self.assertEqual(rows, {('read-states', SIMP, None, 'simp'): (1, 3.0, 1, 3.0),
                                ('noVerdict', None, None, None): (3, 5.5, 1, 2.0)})
        self.assertEqual(out['module_files'], ['ReaderMod', 'SeedMod'])
        fresh = read_times(CAPTURE3 / 'fresh.module-times.tsv')
        self.assertEqual({m: sorted(i) for m, i in out['imports'].items() if m in fresh},
                         {m: sorted(i) for m, (_, i) in fresh.items()})

    def test_an_unknown_reason_text_or_line_exits_2(self):
        for line, why in (('compile: a reason no release wrote', 'the pinned reason-text table does not hold'),
                          ('recheck', 'neither keep nor compile'), ('compile:', 'neither keep nor compile')):
            with self.subTest(line=line):
                verdicts = self.tmp / 'verdicts.json'
                verdicts.write_text(json.dumps({'Other': 'keep', 'Reader': line, 'Seed': None}))
                self.assertEqual(self.gate_run(verdicts)[0], 2)
                self.assertIn(why, self.output)

    def gate_line(self, module, decision, at=None, reason=None, version=2, ns=5, misses=True):
        line = attempt(module, decision, at, reason=reason, ns=ns, version=version)
        if version >= 3 and misses:
            line['uncovered'] = {}
        return line

    def test_a_version_2_line_is_read_through_the_pinned_table(self):
        verdicts = self.tmp / 'usage-verdicts.jsonl'
        verdicts.write_text(jsonl([
            self.gate_line('Other', 'keep'),
            self.gate_line('Reader', 'compile', site('read-states', 2), reason=f'the {SIMP} entries of its closure changed')]))
        code, out = self.gate_run(verdicts)
        self.assertEqual(code, 0, self.output)
        rows = {(r['rule'], r['extension'], r['key']): r['modules'] for r in out['reasons']}
        self.assertEqual(rows[('read-states', SIMP, 'simp')], 1)
        verdicts.write_text(jsonl([self.gate_line('Reader', 'compile', site('read-states', 2), reason='no such text')]))
        self.assertEqual(self.gate_run(verdicts)[0], 2)
        self.assertIn("does not hold 'no such text'", self.output)

    def test_an_artifact_without_usage_verdicts_is_not_read_and_one_with_it_reads_as_the_file(self):
        lines = jsonl([self.gate_line('Other', 'keep'), self.gate_line(
            'Reader', 'compile', site('read-states', 2), reason=f'the {SIMP} entries of its closure changed')])
        plain = self.tmp / 'usage-verdicts.jsonl'
        plain.write_text(lines)
        source = self.archive()
        code, expected = self.gate_run(plain, source=source)
        self.assertEqual(code, 0, self.output)
        artifact = self.tmp / 'buck2-gate-verdict-1'
        artifact.mkdir()
        (artifact / 'gate-verdict.json').write_text('{}')
        empty_zip, full_zip = self.tmp / 'empty.zip', self.tmp / 'full.zip'
        with zipfile.ZipFile(empty_zip, 'w') as z:
            z.writestr('buck2-gate-verdict-1/gate-verdict.json', '{}')
        for unread in (artifact, empty_zip):
            with self.subTest(verdicts=unread.name):
                self.assertEqual(self.gate_run(unread, source=source), (2, None))
                self.assertIn('not read', self.output)
        with zipfile.ZipFile(full_zip, 'w') as z:
            z.writestr('buck2-gate-verdict-1/gate-verdict.json', '{}')
            z.writestr('buck2-gate-verdict-1/usage-verdicts.jsonl', lines)
        self.assertEqual(self.gate_run(full_zip, source=source), (0, expected), self.output)

    COMPARED_TREE = {'A.lean': 'module\n\npublic def a : Nat := 1\n', 'B.lean': 'import A\n\ndef b : Nat := 2\n',
                     'C.lean': '-- a comment\nimport B\n\ndef c : Nat := 3\n', 'D.lean': 'def d : Nat := 4\n',
                     'E.lean': 'def e : Nat := 5\n', 'F.lean': 'def f : Nat := 6\n', 'G.lean': 'def g : Nat := 7\n'}

    def compare(self, gate, harness=None, parts=None):
        """gate-run over COMPARED_TREE, with --compare HARNESS and --closure-parts PARTS where given."""
        verdicts, whatran = self.tmp / 'gate.jsonl', self.tmp / 'whatran.jsonl'
        verdicts.write_text(jsonl(gate))
        extra = []
        for flag, records, name in (('--compare', harness, 'harness.jsonl'), ('--closure-parts', parts, 'parts.jsonl')):
            if records is not None:
                (self.tmp / name).write_text(jsonl(records))
                extra += [flag, self.tmp / name]
        rows = [json.loads(line) for line in (FIXTURES / 'gate-run-whatran.jsonl').read_text().splitlines()[:2]]
        for r, (module, duration) in zip(rows, (('C', '4.0s'), ('G', '2.0s'))):
            r['identity'] = re.sub(r'\(lean \S+\)$', f'(lean {module})', r['identity'])
            r['duration'] = duration
        whatran.write_text(jsonl(rows))
        return self.gate_run(verdicts, *extra, whatran=whatran, source=self.archive(self.COMPARED_TREE))

    def test_the_comparison_with_the_harness_attempt_lines(self):
        gate = [self.gate_line('C', 'compile', site('closure-changed', 2), reason=CLOSURE_TEXT),
                self.gate_line('D', 'compile', site('read-states', 2), reason=f'the {SIMP} entries of its closure changed'),
                self.gate_line('E', 'keep', version=4, ns=5)]
        harness = [*kept('C'), *compiled('D', site('closure-changed', cause='closure-order')), *kept('E', ns=9),
                   *kept('G')]
        code, out = self.compare(gate, harness)
        self.assertEqual(code, 0, self.output)
        comparison = out['comparison']
        self.assertEqual(comparison['site_differs'], ['D'])
        self.assertEqual(comparison['disagree'], [])
        self.assertEqual(comparison['exceptions'], {
            'no-entry': {'modules': ['G'], 'count': 1, 'path_seconds': 0.0},
            'module-file-importer': {'modules': ['C'], 'count': 1, 'path_seconds': 4.0}})
        code, out = self.compare(gate + [self.gate_line('F', 'keep')], harness + compiled('F', binding('F')))
        self.assertEqual(code, 1)
        self.assertEqual([d['module'] for d in out['comparison']['disagree']], ['F'])

    def test_a_post_move_line_without_the_writers_misses_exits_2(self):
        code, _ = self.compare([self.gate_line('E', 'keep', version=4, misses=False)], kept('E'))
        self.assertEqual(code, 2)
        self.assertIn("without the writer's misses", self.output)

    def test_a_format_4_uncomputed_closure_line_exits_2(self):
        line = self.gate_line('C', 'compile', site('closure-changed', cause='uncomputed'), reason=CLOSURE_TEXT,
                              version=4)
        self.assertEqual(self.compare([line], kept('C'))[0], 2)
        self.assertIn('cause uncomputed: its parts cannot tell what changed', self.output)

    def closure_line(self, module, cause=GATE_CLOSURE, rule='closure-changed'):
        """A format-5 gate line of a changed closure, in the envelope the gate writes."""
        line = self.gate_line(module, 'compile', site(rule, 5, cause=cause), reason=CLOSURE_TEXT, version=5)
        return {**line, 'keySets': KEY_SETS}

    def closure_gate(self):
        return [self.closure_line('C'), self.closure_line('D'), self.closure_line('E', 'closure-unrecorded'),
                self.gate_line('G', 'keep', version=5)]

    @staticmethod
    def lake_closure(module, cause, **fields):
        decision, terminal_ = compiled(module, site('closure-changed', 5, cause=cause, **fields), version=5)
        return [{**decision, 'keySets': KEY_SETS}, terminal_]

    def lake_parts(self):
        """Lake's records of the same run: C's tables changed, D's import order, E's tables."""
        return [*self.lake_closure('C', 'closure-tables', tables='Lean.Meta.unificationHintExtension'),
                *self.lake_closure('D', 'closure-order'), *self.lake_closure('E', 'closure-tables'),
                *kept('G', version=5)]

    def test_the_gates_closure_cause_maps_to_no_key_without_closure_parts(self):
        for harness in (None, self.lake_parts()):
            with self.subTest(compare=harness is not None):
                code, out = self.compare(self.closure_gate(), harness)
                self.assertEqual(code, 0, self.output)
                rows = {(r['rule'], r['cause'], r['key']): (r['modules'], r['seconds']) for r in out['reasons']}
                self.assertEqual(rows, {('closure-changed', GATE_CLOSURE, None): (2, 4.0),
                                        ('closure-changed', 'closure-unrecorded', None): (1, 0.0)})
                self.assertEqual(list(out['keys']), ['none'])
        # Lake's own records are read by Lake's causes alone
        code, _ = self.compare(self.closure_gate(), [*self.lake_parts(), *self.lake_closure('F', GATE_CLOSURE)])
        self.assertEqual(code, 2)
        self.assertIn(f'cause {GATE_CLOSURE!r}, which the cause table does not list', self.output)

    def test_closure_parts_key_each_gate_closure_line_by_its_modules_lake_part(self):
        code, out = self.compare(self.closure_gate(), parts=self.lake_parts())
        self.assertEqual(code, 0, self.output)
        self.assertEqual((out['compiled'], out['kept'], out['path'], out['chain_seconds']),
                         (['C', 'D', 'E'], ['G'], ['C'], 4.0))
        rows = {(r['rule'], r['cause'], r['key']): (r['modules'], r['seconds']) for r in out['reasons']}
        self.assertEqual(rows, {('closure-changed', GATE_CLOSURE, 'tables'): (1, 4.0),
                                ('closure-changed', GATE_CLOSURE, None): (1, 0.0),
                                ('closure-changed', 'closure-unrecorded', None): (1, 0.0)})
        self.assertEqual({key: (r['modules'], r['chain_seconds']) for key, r in out['keys'].items()},
                         {'none': (2, 0.0), 'tables': (1, 4.0)})
        for cause, fields in (('closure-derived', {'tables': 'derivedConsts'}), ('closure-both', {})):
            with self.subTest(cause=cause):
                code, out = self.compare([self.closure_line('C')], parts=self.lake_closure('C', cause, **fields))
                self.assertEqual(code, 0, self.output)
                self.assertEqual(list(out['keys']), ['none'])

    def test_closure_parts_refuse_a_lake_record_that_names_no_closure_part(self):
        gate = [self.closure_line('C')]
        self.assertEqual(self.compare(gate, parts=self.lake_closure('C', 'closure-tables'))[0], 0, self.output)
        refused = 'usage-cutoff-chain: C: '
        for name, parts, why in (
                ('no record of the module', self.lake_closure('D', 'closure-tables'), refused),
                ('a keep', kept('C', version=5), refused),
                ('another rule', compiled('C', simp(version=5), version=5), refused),
                ('a closure change with no cause', self.lake_closure('C', None), refused),
                ('an unrecorded closure', self.lake_closure('C', 'closure-unrecorded'), refused),
                ('an uncomputed part', self.lake_closure('C', 'uncomputed'),
                 'cause uncomputed: its parts cannot tell what changed'),
                ("the gate's cause", self.lake_closure('C', GATE_CLOSURE),
                 f'cause {GATE_CLOSURE!r}, which the cause table does not list')):
            with self.subTest(name):
                self.assertEqual(self.compare(gate, parts=parts), (2, None))
                self.assertIn(why, self.output)

    def test_a_closure_cause_the_gate_does_not_write_exits_2(self):
        for name, line, why in (
                ('another text', self.closure_line('C', 'closure-changed (part not recorded)'),
                 "cause 'closure-changed (part not recorded)', which the cause table does not list"),
                ('another rule', self.closure_line('C', rule='used-constant'),
                 f'cause {GATE_CLOSURE!r}, which the cause table does not list'),
                ("Lake's uncomputed part", self.closure_line('C', 'uncomputed'),
                 'cause uncomputed: its parts cannot tell what changed')):
            for parts in (None, self.lake_parts()):
                with self.subTest(name, closure_parts=parts is not None):
                    self.assertEqual(self.compare([line], parts=parts), (2, None))
                    self.assertIn(why, self.output)

    def test_a_gate_line_naming_closure_join_read_whole_maps_by_its_part_else_to_the_key(self):
        def line(module, cause):
            at = site('closure-changed', 5, cause=cause, key='closure-join')
            return {**self.gate_line(module, 'compile', at, reason=CLOSURE_TEXT, version=5), 'keySets': KEY_SETS}
        code, out = self.compare([line('C', 'default-off'), line('D', 'closure-tables')])
        self.assertEqual(code, 0, self.output)
        rows = {(r['cause'], r['key']): r['modules'] for r in out['reasons'] if r['rule'] == 'closure-changed'}
        self.assertEqual(rows, {('default-off', 'closure-join'): 1, ('closure-tables', 'tables'): 1})


if __name__ == '__main__':
    unittest.main()
