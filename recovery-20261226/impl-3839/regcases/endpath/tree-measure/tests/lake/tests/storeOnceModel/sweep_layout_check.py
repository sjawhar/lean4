#!/usr/bin/env python3
"""Check a store-model sweep's Job layout across Jobs, which no single Job can see.

sweep_layout_check.py ROWS.json TEST.lean
sweep_layout_check.py marks RECORD.json

ROWS.json is a list of submit rows, each with an `env` of STORE_ONCE_MODEL_* settings: a sweep's Jobs, its measuring
runs, or both. TEST.lean is the head's `tests/lake/tests/storeOnceModel/Test.lean`, read for `fullOnly`, `namedOnly`,
`modelSystems` and `loweringSettings`. A measuring run sets STORE_ONCE_MODEL_SYSTEMS to model systems only.

A run record (for `marks`) is a JSON object whose paths are relative to it:
- `result`: the gate's result.json (`pod`, `node`, `end`), or, for a run that wrote none, `pod`, `node` and `end`;
- `start`: the run's start, its Job's creation (the pool's job-created.txt);
- `snapshots`: the hourly node record files, each block a `== TIME node NODE` line, a `TYPE cpu=… memory=…` line and
  the node's pods with NS, NAME, OWNER and PHASE columns and, where recorded, FINISHED (the containers' finishedAt);
- `scheduled`: the `gcloud logging read` of the `Scheduled` events naming the node (timestamp, namespace, pod and,
  optionally, the message);
- `owner_kinds` (optional): pod listings with owner kinds kept beside the read; `daemonsets` (optional): the DaemonSet
  list (`kubectl get daemonsets -A`) taken when the read was made.

Exit 0 and print OK when:
- no Job sets a test-only setting of `loweringSettings`, which lower the bounded search's thresholds for the small
  cases alone;
- neither `fullOnly` nor `namedOnly` holds a model system, so that no tier or shard searches one;
- each measuring run names one model system and nothing else, sets STORE_ONCE_MODEL_TASKS=110, its named Job's task
  count, and takes no RUN and no SHARD;
and, where the rows hold a sweep's Jobs:
- every Job gives the same STORE_ONCE_MODEL_SET_ASIDE, FULL, TWO_BOUND and BOUND (the same value, or none);
- the named Jobs (STORE_ONCE_MODEL_RUN) take no SHARD and no SYSTEMS, and their run lists name each set-aside system
  exactly once and nothing else;
- each named Job of a model system's sweep system runs that system alone and sets STORE_ONCE_MODEL_TASKS=110;
- the strided Jobs take no RUN and no SYSTEMS and are shards 1/n to n/n of one n, each once;
- each fullOnly system falls in exactly one strided Job (`fullOnlyHere`: its index mod n, plus 1), and no Job is
  missing for it.
Each failure is printed as one line, and the exit status is 1.

`marks` prints each placement in a record's read, up to its end where the record gives one, as the run's own, a
DaemonSet pod or another pod: by the owner kind that a snapshot or owner-kinds listing gives it, else by its name less
its last `-` part naming a DaemonSet of its namespace in the DaemonSet list, else as another pod. With snapshots, it
also prints the node's type and each pod that ran beside the run.
"""
import json
import re
import sys
from datetime import datetime
from pathlib import Path

SAME = ['STORE_ONCE_MODEL_SET_ASIDE', 'STORE_ONCE_MODEL_FULL', 'STORE_ONCE_MODEL_TWO_BOUND', 'STORE_ONCE_MODEL_BOUND']
TASKS = '110'
OWN, DAEMONSET, OTHER = "the run's own", 'DaemonSet pod', 'another pod'
ENDED = {'Succeeded', 'Failed'}


def names(text):
    out = []
    for part in filter(None, (text or '').split(',')):
        keys, _, index = part.partition(':')
        out.append((int(keys), int(index)))
    return out


def label(systems):
    return ','.join(f'{keys}:{index}' for keys, index in systems)


def lean_list(test_lean, name, kind):
    m = re.search(rf'^def {name} : List {kind} :=\s*\[([^\]]*)\]', test_lean, re.M)
    if not m:
        raise SystemExit(f'{name} not found in Test.lean')
    return m.group(1)


def strings(test_lean, name):
    return re.findall(r'"([^"]+)"', lean_list(test_lean, name, 'String'))


def model_systems(test_lean):
    pairs = re.findall(r'\("([^"]+)", (\d+)\)', lean_list(test_lean, 'modelSystems', r'\(String × Nat\)'))
    if not pairs:
        raise SystemExit('modelSystems in Test.lean lists no model system')
    return {name: (2, int(index)) for name, index in pairs}


def when(text):
    return datetime.fromisoformat(text.replace('Z', '+00:00'))


def stamp(time):
    return time.strftime('%Y-%m-%dT%H:%M:%SZ')


class Block:
    def __init__(self, time, node):
        self.time, self.node, self.type, self.rows = time, node, None, []


def blocks(path):
    out, block, columns = [], None, None
    for line in Path(path).read_text().splitlines():
        m = re.fullmatch(r'== (\S+) node (\S+)', line)
        if m:
            block, columns = Block(when(m[1]), m[2]), None
            out.append(block)
            continue
        # kubectl pads columns with at least two spaces, and a header such as NODE SELECTOR holds one.
        heads = re.split(r'\s{2,}', line.strip())
        if 'NAME' in heads:
            columns = heads
            if block is None:
                block = Block(None, None)
                out.append(block)
            continue
        m = re.fullmatch(r'(\S+) cpu=\S+ memory=\S+', line)
        if m and block is not None and columns is None:
            block.type = m[1]
            continue
        fields = line.split()
        if columns and len(fields) == len(columns):
            row = dict(zip(columns, fields))
            block.rows.append((row.get('NS', row.get('NAMESPACE')), row['NAME'], row.get('OWNER'), row.get('PHASE'),
                               finished(path, row.get('FINISHED'))))
    return out


def finished(path, text):
    times = [t for t in (text or '').split(',') if t and t != '<none>']
    try:
        return max(map(when, times)) if times else None
    except ValueError:
        raise SystemExit(f'{path}: FINISHED {text} is not a time')


def scheduled(path):
    out = []
    for n, line in enumerate(Path(path).read_text().splitlines(), 1):
        if not line.strip() or line.startswith('=='):
            continue
        fields = line.split('\t')
        try:
            time = when(fields[0])
        except ValueError:
            time = None
        if time is None or len(fields) < 3:
            raise SystemExit(f'{path}:{n}: not a Scheduled event (timestamp, namespace, pod): {line}')
        m = re.search(r' to (\S+)$', fields[3]) if len(fields) > 3 else None
        out.append((time, fields[1], fields[2], m[1] if m else None))
    return out


def listed(value):
    return [value] if isinstance(value, str) else value


class Record:
    def __init__(self, path):
        path = Path(path)
        spec = json.loads(path.read_text())
        at = lambda key: path.parent / spec[key]
        self.path = path
        if 'result' in spec:
            result = json.loads(at('result').read_text())
        else:
            result = {key: spec[key] for key in ('pod', 'node', 'end') if key in spec}
        self.pod, self.node = result.get('pod'), result.get('node')
        self.end = when(result['end']) if result.get('end') else None
        self.start = when(spec['start']) if spec.get('start') else None
        self.snapshots = [b for p in listed(spec.get('snapshots', [])) for b in blocks(path.parent / p)]
        self.listings = [b for p in listed(spec.get('owner_kinds', [])) for b in blocks(path.parent / p)]
        self.daemonsets = None
        if 'daemonsets' in spec:
            self.daemonsets = {(ns, name) for b in blocks(at('daemonsets')) for ns, name, *_ in b.rows}
        self.scheduled = scheduled(at('scheduled')) if 'scheduled' in spec else None
        self.kinds = {(ns, name): owner for b in self.snapshots + self.listings for ns, name, owner, *_ in b.rows
                      if owner}

    def classify(self, ns, name):
        kind = self.kinds.get((ns, name))
        if kind is not None:
            return (DAEMONSET if 'DaemonSet' in kind.split(',') else OTHER), f'owner kind {kind}'
        if self.daemonsets is None:
            return OTHER, 'no owner kind'
        if (ns, name.rpartition('-')[0]) in self.daemonsets:
            return DAEMONSET, 'DaemonSet list'
        return OTHER, 'no owner kind, not in the DaemonSet list'

    def within(self, time):
        return self.end is None or time <= self.end

    def during(self, time):
        return self.start <= time and self.within(time)

    def marks(self):
        out = []
        for time, ns, name, _ in sorted(self.scheduled):
            if not self.within(time):
                continue
            mark, how = (OWN, 'its pod') if name == self.pod else self.classify(ns, name)
            out.append((time, ns, name, mark, how))
        return out

    def beside(self):
        out = [f'{ns}/{name} placed at {stamp(time)}' for time, ns, name, mark, _ in self.marks()
               if mark == OTHER and self.during(time)]
        seen = {}
        for b in self.snapshots:
            if b.node != self.node or b.time is None or not self.during(b.time):
                continue
            for ns, name, _, phase, finish in b.rows:
                if name == self.pod or self.classify(ns, name)[0] != OTHER:
                    continue
                if phase not in ENDED:
                    seen.setdefault(f'{ns}/{name}', []).append(f'{phase or "no phase"} at {stamp(b.time)}')
                elif finish is not None and finish > self.start:
                    seen.setdefault(f'{ns}/{name}', []).append(f'{phase} at {stamp(b.time)}, finished {stamp(finish)}')
        return out + [f'{pod} listed {", ".join(times)}' for pod, times in seen.items()]

    def types(self):
        return {b.type for b in self.snapshots if b.node == self.node and b.type}


def marks_report(record):
    if record.scheduled is None or record.pod is None:
        raise SystemExit(f'{record.path}: marks needs a record with a read and its run\'s pod')
    marks = record.marks()
    lines = [f'{stamp(time)} {ns}/{name} {mark} ({how})' for time, ns, name, mark, how in marks]
    count = lambda kind: sum(1 for m in marks if m[3] == kind)
    cut = f'up to {stamp(record.end)}' if record.end else 'with no end given'
    lines.append(f'DaemonSet pods {count(DAEMONSET)}, other pods {count(OTHER)}, its own {count(OWN)}, {cut}')
    if record.snapshots:
        lines.append(f'node type: {", ".join(sorted(record.types())) or "none in its snapshots"}')
        beside = ('; '.join(record.beside()) or 'none') if record.start else 'unknown, as the record gives no start'
        lines.append(f'beside the run: {beside}')
    return lines


def lowering_errors(envs, lowering):
    return [f'{rid}: sets {key}, a test-only setting that lowers a threshold of the bounded search for the small '
            'cases alone' for rid, env in envs for key in lowering if key in env]


def model_errors(test_lean, models):
    return [f'{tier} holds the model system {name}, which only its named Job and a measuring run search'
            for tier in ('fullOnly', 'namedOnly') for name in strings(test_lean, tier) if name in models]


def measuring_errors(measuring):
    errors = []
    for rid, env in measuring:
        systems = [s for s in env['STORE_ONCE_MODEL_SYSTEMS'].split(',') if s]
        if len(systems) != 1:
            errors.append(f'{rid}: a measuring run searches {",".join(systems)}, but each model system runs alone')
        for bad in ('STORE_ONCE_MODEL_RUN', 'STORE_ONCE_MODEL_SHARD'):
            if env.get(bad):
                errors.append(f'{rid}: a measuring run sets {bad}')
        if env.get('STORE_ONCE_MODEL_TASKS') != TASKS:
            errors.append(f'{rid}: STORE_ONCE_MODEL_TASKS is {env.get("STORE_ONCE_MODEL_TASKS", "unset")}, not {TASKS}, '
                          "its named Job's task count")
    return errors


def sweep_errors(envs, full_only_names, models):
    errors = []
    for key in SAME:
        values = {env.get(key) for _, env in envs}
        if len(values) != 1:
            errors.append(f'{key} differs between Jobs: {sorted(map(str, values))}')
    aside = names(envs[0][1].get('STORE_ONCE_MODEL_SET_ASIDE'))
    if len(set(aside)) != len(aside):
        errors.append('STORE_ONCE_MODEL_SET_ASIDE names a system twice')
    named = [(rid, env) for rid, env in envs if env.get('STORE_ONCE_MODEL_RUN')]
    strided = [(rid, env) for rid, env in envs if not env.get('STORE_ONCE_MODEL_RUN')]
    bounded = set(models.values())
    ran = []
    for rid, env in named:
        for bad in ('STORE_ONCE_MODEL_SHARD', 'STORE_ONCE_MODEL_SYSTEMS'):
            if env.get(bad):
                errors.append(f'{rid}: a named Job sets {bad}')
        systems = names(env['STORE_ONCE_MODEL_RUN'])
        ran += systems
        if not bounded & set(systems):
            continue
        if len(systems) != 1:
            errors.append(f'{rid}: one named Job runs {label(systems)}, but the sweep system of each model system runs '
                          'alone in its own')
        elif env.get('STORE_ONCE_MODEL_TASKS') != TASKS:
            errors.append(f'{rid}: STORE_ONCE_MODEL_TASKS is {env.get("STORE_ONCE_MODEL_TASKS", "unset")}, not {TASKS}')
    for system in sorted(set(ran) | set(aside)):
        count = ran.count(system)
        if system not in aside:
            errors.append(f'{system[0]}:{system[1]} is run by a named Job but not set aside')
        elif count != 1:
            errors.append(f'{system[0]}:{system[1]} is set aside and named by {count} Jobs, not 1')
    shards = []
    for rid, env in strided:
        if env.get('STORE_ONCE_MODEL_SYSTEMS'):
            errors.append(f'{rid}: a strided Job sets STORE_ONCE_MODEL_SYSTEMS')
        shard = env.get('STORE_ONCE_MODEL_SHARD', '1/1')
        m = re.fullmatch(r'(\d+)/(\d+)', shard)
        if not m:
            errors.append(f'{rid}: STORE_ONCE_MODEL_SHARD={shard} is not i/n')
            continue
        shards.append((int(m.group(1)), int(m.group(2))))
    ns = {n for _, n in shards}
    if len(ns) > 1:
        errors.append(f'strided Jobs use more than one n: {sorted(ns)}')
    elif ns:
        n = ns.pop()
        got = sorted(i for i, _ in shards)
        if got != list(range(1, n + 1)):
            errors.append(f'strided Jobs are shards {got} of {n}, not 1 to {n} each once')
        for j, name in enumerate(full_only_names):
            if got.count(j % n + 1) != 1:
                errors.append(f'fullOnly {name} belongs to shard {j % n + 1}/{n}, which {got.count(j % n + 1)} Jobs take')
    elif full_only_names:
        errors.append('no strided Job, so no Job runs the fullOnly systems')
    return errors


def is_measuring(env, models):
    systems = [s for s in (env.get('STORE_ONCE_MODEL_SYSTEMS') or '').split(',') if s]
    return bool(systems) and all(s in models for s in systems)


def check(rows, test_lean):
    models = model_systems(test_lean)
    envs = [(r.get('id', f'row{i}'), r.get('env', {})) for i, r in enumerate(rows)]
    measuring = [(rid, env) for rid, env in envs if is_measuring(env, models)]
    sweep = [(rid, env) for rid, env in envs if not is_measuring(env, models)]
    errors = lowering_errors(envs, strings(test_lean, 'loweringSettings')) + model_errors(test_lean, models)
    errors += measuring_errors(measuring)
    if sweep:
        errors += sweep_errors(sweep, strings(test_lean, 'fullOnly'), models)
    return errors


def main():
    args = sys.argv[1:]
    if len(args) == 2 and args[0] == 'marks':
        print('\n'.join(marks_report(Record(args[1]))))
        return
    if len(args) != 2:
        raise SystemExit('usage: sweep_layout_check.py ROWS.json TEST.lean | marks RECORD.json')
    rows = json.load(open(args[0]))
    test_lean = open(args[1]).read()
    errors = check(rows, test_lean)
    for e in errors:
        print(e)
    if errors:
        sys.exit(1)
    models = model_systems(test_lean)
    measuring = sum(1 for r in rows if is_measuring(r.get('env', {}), models))
    named = sum(1 for r in rows if r.get('env', {}).get('STORE_ONCE_MODEL_RUN'))
    print(f'OK: {len(rows)} Jobs, {named} named, {len(rows) - named - measuring} strided, {measuring} measuring')


if __name__ == '__main__':
    main()
