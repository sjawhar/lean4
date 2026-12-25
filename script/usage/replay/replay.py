#!/usr/bin/env python3
"""The replay's corpus gate (LINUX-2693, script/usage/replay/README.md).

Usage:
  replay.py gate CAPTURE_SUMMARY.json
  replay.py selftest

`gate` reads a capture's summary.json (script/usage/capture/README.md) and prints, as one JSON object, what the replay
Job reads from that corpus: the head's decisions (`replay.decisions`), the truth (`truth.tsv`), the head build's module
times, and the toolchain the capture built and decided with. A capture whose head `lake usage replay decide` step did
not end ok, that ran no replay step, or that has no truth, is not scored: `gate` prints `UNKNOWN: <why>` and exits 3.

Exit: 0; 1 when `selftest` fails; 3 when `gate` refuses the corpus.
"""
import json
import sys

UNKNOWN = 'UNKNOWN'


def gate(summary):
    """What the replay reads from a capture with summary `summary`, or the reason it scores nothing."""
    replay = summary.get('replay')
    if not isinstance(replay, dict):
        return f'{UNKNOWN}: the capture ran no replay step (it was made before the replay)'
    decisions = replay.get('decisions')
    if not isinstance(decisions, str) or not decisions.startswith('head/'):
        return f'{UNKNOWN}: the capture has no decisions: {decisions}'
    if not isinstance(summary.get('truth'), dict):
        return f'{UNKNOWN}: the capture has no truth: {summary.get("truth")}'
    inputs = summary.get('inputs', {})
    toolchain = inputs.get('toolchain')
    if not isinstance(toolchain, dict) or not all(toolchain.get(k) for k in ('object', 'generation', 'sha256')):
        return f'{UNKNOWN}: the capture names no toolchain'
    head = summary.get('phases', {}).get('head', {})
    return {'decisions': decisions, 'truth': 'truth.tsv',
            'times': 'head/module-times.tsv' if isinstance(head.get('modules_with_outputs'), int) else None,
            'toolchain': toolchain, 'rev': inputs.get('rev'), 'corpus': inputs.get('corpus'),
            'lean_githash': summary.get('lean_githash')}


def selftest():
    fails = []

    def check(ok, what):
        print(('ok   ' if ok else 'FAIL ') + what)
        if not ok:
            fails.append(what)

    tc = {'object': 'in/x/toolchain.tar.zst', 'generation': '1', 'sha256': 'a' * 64}
    good = {'replay': {'unknown': 0, 'decisions': 'head/replay-decisions.jsonl.zst'}, 'truth': {'classes': {}},
            'inputs': {'toolchain': tc, 'rev': 'r', 'corpus': 'c'}, 'phases': {'head': {'modules_with_outputs': 3}},
            'lean_githash': 'g'}
    g = gate(good)
    check(isinstance(g, dict) and g['decisions'] == 'head/replay-decisions.jsonl.zst' and g['times'], 'a capture whose decide ended ok is read')
    failed = dict(good, replay={'unknown': 1, 'decisions': 'UNKNOWN: lake usage replay decide exited 2'})
    check(gate(failed) == f'{UNKNOWN}: the capture has no decisions: UNKNOWN: lake usage replay decide exited 2',
          'a capture whose decide failed is UNKNOWN')
    old = {k: v for k, v in good.items() if k != 'replay'}
    check(str(gate(old)).startswith(f'{UNKNOWN}: the capture ran no replay step'), 'a capture with no replay step is UNKNOWN')
    no_truth = dict(good, truth='UNKNOWN: no truth, the base or the head was not built')
    check(str(gate(no_truth)).startswith(f'{UNKNOWN}: the capture has no truth'), 'a capture with no truth is UNKNOWN')
    no_tc = dict(good, inputs={'rev': 'r'})
    check(gate(no_tc) == f'{UNKNOWN}: the capture names no toolchain', 'a capture that names no toolchain is UNKNOWN')
    print(f'replay.py selftest: {len(fails)} failed')
    return 1 if fails else 0


def main(argv):
    if argv[:1] == ['selftest']:
        return selftest()
    if len(argv) != 2 or argv[0] != 'gate':
        print(__doc__, file=sys.stderr)
        return 2
    try:
        summary = json.load(open(argv[1]))
    except (OSError, ValueError) as e:
        print(f'{UNKNOWN}: the capture summary cannot be read: {e}')
        return 3
    g = gate(summary)
    if isinstance(g, str):
        print(g)
        return 3
    print(json.dumps(g, sort_keys=True))
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
