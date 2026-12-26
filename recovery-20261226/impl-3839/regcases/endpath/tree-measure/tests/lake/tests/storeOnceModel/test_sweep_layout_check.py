#!/usr/bin/env python3
"""Trial layouts for sweep_layout_check.py: B's settings on a sweep's Jobs and on the measuring runs, with a refusal
for each test-only threshold and each tier that holds a model system, and the marks of the read of 2ca93e03.

python3 test_sweep_layout_check.py -v
"""
import json
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
CHECK = HERE / 'sweep_layout_check.py'
TEST_LEAN = HERE / 'Test.lean'
RECORDS = HERE / 'sweep_layout'

SET_ASIDE = '2:26114,2:26752,2:26756,2:26816,2:26820'
LOWERING = ['STORE_ONCE_MODEL_TEST_STOP_SECONDS', 'STORE_ONCE_MODEL_TEST_STOP_PERCENT']


def rows(changes=None):
    common = {'L22_TESTS': 'storeOnceModel', 'STORE_ONCE_MODEL_FULL': '1', 'STORE_ONCE_MODEL_TWO_BOUND': '6',
              'STORE_ONCE_MODEL_SET_ASIDE': SET_ASIDE, 'STORE_ONCE_MODEL_TRACE_SYSTEMS': '1'}
    jobs = {
        'named-2:26752': {**common, 'STORE_ONCE_MODEL_RUN': '2:26752', 'STORE_ONCE_MODEL_TASKS': '110'},
        'named-2:26756': {**common, 'STORE_ONCE_MODEL_RUN': '2:26756', 'STORE_ONCE_MODEL_TASKS': '110'},
        'named-2:26114,2:26816': {**common, 'STORE_ONCE_MODEL_RUN': '2:26114,2:26816'},
        'named-2:26820': {**common, 'STORE_ONCE_MODEL_RUN': '2:26820'},
        **{f'strided-{i}': {**common, 'STORE_ONCE_MODEL_SHARD': f'{i}/5'} for i in range(1, 6)},
    }
    return changed(jobs, changes)


def measuring(changes=None):
    jobs = {f'measure-{name}': {'L22_TESTS': 'storeOnceModel', 'STORE_ONCE_MODEL_SYSTEMS': name,
                                'STORE_ONCE_MODEL_TASKS': '110'} for name in ('model26752', 'model26756')}
    return changed(jobs, changes)


def changed(jobs, changes):
    for rid, env in (changes or {}).items():
        for key, value in env.items():
            if value is None:
                jobs[rid].pop(key, None)
            else:
                jobs[rid][key] = value
    return [{'id': rid, 'env': env} for rid, env in jobs.items()]


class Case(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)

    def check(self, layout, test_lean=TEST_LEAN):
        (self.tmp / 'rows.json').write_text(json.dumps(layout))
        return subprocess.run([sys.executable, str(CHECK), str(self.tmp / 'rows.json'), str(test_lean)],
                              capture_output=True, text=True)

    def assertPasses(self, layout, line, test_lean=TEST_LEAN):
        r = self.check(layout, test_lean)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(r.stdout.splitlines(), [line])

    def assertRefuses(self, layout, *lines, test_lean=TEST_LEAN):
        r = self.check(layout, test_lean)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertEqual(r.stdout.splitlines(), list(lines))

    def lean_with(self, old, new):
        text = TEST_LEAN.read_text()
        self.assertIn(old, text)
        path = self.tmp / 'Test.lean'
        path.write_text(text.replace(old, new, 1))
        return path


SWEEP_OK = 'OK: 9 Jobs, 4 named, 5 strided, 0 measuring'
MEASURING_OK = 'OK: 2 Jobs, 0 named, 0 strided, 2 measuring'


class Settings(Case):
    """Each refusal beside the layout that it changes, which passes."""

    def test_sweep_passes(self):
        self.assertPasses(rows(), SWEEP_OK)

    def test_measuring_runs_pass(self):
        self.assertPasses(measuring(), MEASURING_OK)

    def test_sweep_with_its_measuring_runs_passes(self):
        self.assertPasses(rows() + measuring(), 'OK: 11 Jobs, 4 named, 5 strided, 2 measuring')

    def test_named_job_with_each_threshold_lowered(self):
        for key in LOWERING:
            with self.subTest(key=key):
                self.assertRefuses(rows({'named-2:26752': {key: '1000'}}),
                                   f'named-2:26752: sets {key}, a test-only setting that lowers a threshold of the '
                                   'bounded search for the small cases alone')

    def test_measuring_run_with_each_threshold_lowered(self):
        for key in LOWERING:
            with self.subTest(key=key):
                self.assertRefuses(measuring({'measure-model26756': {key: '50'}}),
                                   f'measure-model26756: sets {key}, a test-only setting that lowers a threshold of '
                                   'the bounded search for the small cases alone')

    def test_strided_job_with_a_threshold_lowered(self):
        self.assertRefuses(rows({'strided-3': {LOWERING[0]: '1000'}}),
                           f'strided-3: sets {LOWERING[0]}, a test-only setting that lowers a threshold of the '
                           'bounded search for the small cases alone')

    def test_full_only_holds_a_model_system(self):
        lean = self.lean_with('"keptLinkHold2"]', '"keptLinkHold2", "model26752"]')
        self.assertPasses(rows(), SWEEP_OK)
        self.assertRefuses(rows(), 'fullOnly holds the model system model26752, which only its named Job and a '
                           'measuring run search', test_lean=lean)

    def test_named_only_holds_a_model_system(self):
        lean = self.lean_with('["reentry", "tworepeat"]', '["reentry", "tworepeat", "model26756"]')
        self.assertRefuses(measuring(), 'namedOnly holds the model system model26756, which only its named Job and a '
                           'measuring run search', test_lean=lean)

    def test_measuring_run_of_both_model_systems(self):
        self.assertRefuses(measuring({'measure-model26752': {'STORE_ONCE_MODEL_SYSTEMS': 'model26752,model26756'}}),
                           'measure-model26752: a measuring run searches model26752,model26756, but each model '
                           'system runs alone')

    def test_measuring_run_with_another_task_count(self):
        self.assertRefuses(measuring({'measure-model26752': {'STORE_ONCE_MODEL_TASKS': '32'}}),
                           "measure-model26752: STORE_ONCE_MODEL_TASKS is 32, not 110, its named Job's task count")

    def test_named_job_of_26752_with_another_task_count(self):
        self.assertRefuses(rows({'named-2:26752': {'STORE_ONCE_MODEL_TASKS': None}}),
                           'named-2:26752: STORE_ONCE_MODEL_TASKS is unset, not 110')

    def test_26752_and_26756_in_one_named_job(self):
        layout = rows({'named-2:26752': {'STORE_ONCE_MODEL_RUN': '2:26752,2:26756'}})
        layout = [r for r in layout if r['id'] != 'named-2:26756']
        self.assertRefuses(layout, 'named-2:26752: one named Job runs 2:26752,2:26756, but the sweep system of each '
                           'model system runs alone in its own')


MARK = re.compile(r"(\S+Z) (\S+) (the run's own|DaemonSet pod|another pod) \((.*)\)")


class Marks(unittest.TestCase):
    """The read of 2ca93e03, cut at the measuring run's end 18:16:16Z and keeping its 15:00Z start."""

    def marks(self, record):
        r = subprocess.run([sys.executable, str(CHECK), 'marks', str(RECORDS / record)], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        return r.stdout.splitlines()

    def placements(self, lines):
        return [m.groups() for m in map(MARK.fullmatch, lines) if m]

    def assertSmallCase(self, placements):
        daemonsets = [p for p in placements if p[2] == 'DaemonSet pod']
        self.assertEqual(len(daemonsets), 13)
        self.assertEqual({p[0] for p in daemonsets}, {'2026-12-22T15:12:11Z'})
        others = [p for p in placements if p[2] == 'another pod']
        self.assertEqual([p[0] for p in others], ['2026-12-22T18:08:30Z'])
        own = [p for p in placements if p[2] == "the run's own"]
        self.assertEqual([(p[0], p[1]) for p in own], [('2026-12-22T15:13:28Z', 'builds-linux/lbp-gate-82xst-sxpr7')])
        self.assertTrue(all(p[0] <= '2026-12-22T18:16:16Z' for p in placements))

    def test_owner_kinds_from_the_stored_listing(self):
        lines = self.marks('82xst.json')
        placements = self.placements(lines)
        self.assertSmallCase(placements)
        self.assertEqual({p[3] for p in placements if p[2] == 'DaemonSet pod'}, {'owner kind DaemonSet'})
        self.assertEqual([p[3] for p in placements if p[2] == 'another pod'], ['owner kind Job'])
        self.assertIn('DaemonSet pods 13, other pods 1, its own 1, up to 2026-12-22T18:16:16Z', lines)

    def test_daemonset_list_gives_the_same_marks(self):
        by_list = self.placements(self.marks('82xst-by-daemonsets.json'))
        self.assertSmallCase(by_list)
        self.assertEqual({p[3] for p in by_list if p[2] == 'DaemonSet pod'}, {'DaemonSet list'})
        by_kind = self.placements(self.marks('82xst.json'))
        self.assertEqual([p[:3] for p in by_list], [p[:3] for p in by_kind])


class Beside(Case):
    """A pod counts as beside a run only where it ran during the run: placed after the run's start, shown still running
    by a snapshot, or shown by a snapshot to have finished after the run's start."""

    def beside(self, record):
        r = subprocess.run([sys.executable, str(CHECK), 'marks', str(record)], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        return [line for line in r.stdout.splitlines() if line.startswith('beside the run: ')]

    def with_finish(self, start):
        spec = json.loads((RECORDS / 'xbtzj.json').read_text())
        lines, ended = [], None
        for line in (RECORDS / spec['snapshots'][0]).read_text().splitlines():
            if line.startswith('NS '):
                line += '  FINISHED'
            elif line.endswith(' Succeeded'):
                ended = '/'.join(line.split()[:2])
                # The builds-bet Job's Completed event in the cluster's event log.
                line += '  2026-12-22T19:36:58Z'
            elif line.endswith(' Running'):
                line += '  <none>'
            lines.append(line)
        (self.tmp / 'snapshots.txt').write_text('\n'.join(lines) + '\n')
        record = {'pod': spec['pod'], 'node': spec['node'], 'start': start,
                  'scheduled': str(RECORDS / spec['scheduled']), 'snapshots': [str(self.tmp / 'snapshots.txt')]}
        (self.tmp / 'record.json').write_text(json.dumps(record))
        return self.tmp / 'record.json', ended

    def test_pod_that_ended_before_the_run_does_not_count(self):
        self.assertEqual(self.beside(RECORDS / 'xbtzj.json'), ['beside the run: none'])

    def test_still_running_pod_counts(self):
        [line] = self.beside(RECORDS / 'kjz2q.json')
        self.assertIn('builds-linux/pod-1 listed', line)

    def test_pod_that_finished_after_the_run_start_counts(self):
        record, ended = self.with_finish('2026-12-22T19:36:00Z')
        [line] = self.beside(record)
        self.assertIn(f'{ended} listed', line)

    def test_pod_that_finished_before_the_run_start_does_not_count(self):
        record, _ = self.with_finish('2026-12-22T19:46:42Z')
        self.assertEqual(self.beside(record), ['beside the run: none'])


if __name__ == '__main__':
    unittest.main()
