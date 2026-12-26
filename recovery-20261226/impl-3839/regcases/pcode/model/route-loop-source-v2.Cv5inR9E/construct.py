#!/usr/bin/env python3
# Copyright (c) 2026 Lean FRO. All rights reserved.
from difflib import unified_diff
from hashlib import sha1, sha256
from pathlib import Path
from stat import S_IMODE
import json
import re
import subprocess

root = Path(__file__).resolve().parent
model = root.parent
pcode = model.parent
workspace = Path('/legion/workspaces/sjawhar/lean4/linux-3839')
v2 = model / 'routefrontier-repair-v2.2gqfmvm7'
old = model / 'layerqual-entry-source.lFFh3a'
v1 = model / 'route-loop-source.hwzuQZox'
source = 'tests/lake/tests/storeOnceModel/Test.lean'
target = 'tests/lake/tests/storeOnceModel/routeloop/Test.lean'
base_path = model / 'livebelow-entry-source.XnVf49/base' / source
archive = pcode.parent.parent / 'gate-runtime/pool-state/lbp-l22-laketests-full-20261225t232014z-0ef5e9/out/record.tar.zst'
expected = {
    base_path: 'a3b3a5382fe9da200b7b58fb55e4489c755e7eb3790718262655ddff63fd7497',
    v2 / 'candidate.lean': 'eab59d7cfaf6041d34c77a142894a4d62bd4db9ab97db96c30683d1b0b571195',
    pcode.parent.parent / 'final-stack-diff.patch': '09c60f5df6ae60209202383c36c31029669d119f6840e62614c7a5fb952014d2',
    pcode / 'runtime/patches/patch-02-runtime-v8.patch': 'f3fc4d8258cc5fdc896a4f26523a631ccc02e112b39b3b171e3ca2e5ddf58817',
    model / 'patches-v/patch-03-model-v8-55b189bf.patch': '55b189bfd6abdf1f2044bf6c5bb259b9bb327633a962f6f1b62503336ab792bb',
    v2 / 'overlay/tests/lake/tests/storeOnceModel/routequal/test.sh': '8fdc504fa428470497f69b57babef4e3d1c5bf815a3bd5065e3076d457c01578',
    v2 / 'overlay/tests/lake/tests/storeOnceModel/routequal/clean.sh': '3e8a4ee55d8b3c8f7fd246e3cacfd8249741ea78c4bd49848b8df7f69f2b014e',
    old / 'main.lean': '02ab8e83c3641c66343764c6e41042ec4cb8ad983a976b427b5f0cd21b2aa3b1',
    v1 / 'SHA256SUMS': 'e9e52b9b5414d896ac6ae07816ee397ad696bf50285a1cc6294418a10ff3bd76',
    v1 / 'artifact-manifest.tsv': '17a890315db832b5b377491f5d2df65148d7c7d2a87535f2dd831812c6f8a146',
    archive: 'e59d43644311ec836a659cba08c0c58b919a6f3c7b562c993443bc8cf98c204a',
}
read_only = [pcode / 'brief-route-loop-source.md', model / 'route-loop-reference-evidence.json',
             model / 'layerqual-repaired-v1-result.md', workspace / 'tests/README.md',
             workspace / 'tests/lake/tests/common.sh', v2 / 'main.lean', v2 / 'construct.py',
             v2 / 'source-report.md', old / 'construct.py', old / 'source-report.md',
             old / 'overlay/tests/lake/tests/storeOnceModel/layerqual/test.sh',
             old / 'overlay/tests/lake/tests/storeOnceModel/layerqual/clean.sh']
v1_before = {path.relative_to(v1): (sha256(path.read_bytes()).hexdigest(), S_IMODE(path.stat().st_mode))
             for path in v1.rglob('*') if path.is_file()}
log = []


def digest(data):
    return sha256(data).hexdigest()


def blob(data):
    return sha1(f'blob {len(data)}\0'.encode() + data).hexdigest()


def emit(text):
    print(text)
    log.append(text)


def create(relative, content, mode=0o444):
    path = root / relative
    path.parent.mkdir(parents=True, exist_ok=True)
    data = content.encode() if isinstance(content, str) else content
    with path.open('xb') as stream:
        stream.write(data)
    path.chmod(mode)
    return path


def delta(before, after, left, right):
    return ''.join(unified_diff(before.splitlines(keepends=True), after.splitlines(keepends=True),
                                fromfile=left, tofile=right))


for path, wanted in expected.items():
    actual = digest(path.read_bytes())
    assert actual == wanted, (str(path), wanted, actual)
    emit(f'input-sha256 {actual} {path}')
inputs = {path: digest(path.read_bytes()) for path in [*expected, *read_only]}
for path in read_only:
    emit(f'read-input-sha256 {inputs[path]} {path}')
create('requirements-brief.md', (pcode / 'brief-route-loop-source.md').read_bytes())
base = base_path.read_bytes()
marker = b'def main : IO Unit := do\n'
boundary = base.index(marker)
prefix = base[:boundary]
assert boundary == 401882 and prefix.count(b'\n') == 7007
assert len(base) == 411255 and base.count(marker) == 1
assert digest(prefix) == 'cf13416df43ba9d52d7136d6d8555e3230775ec795ece40c67d79aad74b98cf6'
assert blob(base) == '1c6bdec31a955a42cc7b2fa7e079f1b4369521e3'
create('base/' + source, base)
candidate = (v2 / 'candidate.lean').read_bytes()
create('candidate.lean', candidate)
main = (root / 'main.lean').read_bytes()
assert main.count(marker) == 1
suffix = candidate + b'\n' + main
full = prefix + suffix
create('suffix.lean', suffix)
create('overlay/' + target, full, 0o644)
assert full[:boundary] == base[:boundary]
assert full[boundary:boundary + len(candidate)] == candidate
assert full[boundary:] == suffix
assert full.count(marker) == 1
main_text = main.decode()
assert main_text.count('RouteFrontier.exploreLayered item.sys item.impl false (some pulse)') == 1
for forbidden in ['runSystem', 'runReplays', 'RouteQualification.', '#eval', 'exploreParallel']:
    assert forbidden not in main_text, forbidden
assert 'pulse.set {}\n    progress.modify (·.add stats)' in main_text
assert 'catch' not in main_text
for field in ['fingerprint', 'tableData', 'table', 'log', 'secondNames', 'prune']:
    assert 'e.state.' + field in main_text, field
for field in ['nextRecord', 'nextJoin', 'reservations', 'records', 'live', 'joins', 'kept',
              'keptLinks', 'holders', 'keyHolders', 'jobRecords', 'index']:
    assert 'table.' + field in main_text, field
for field in ['through', 'byKey', 'byTarget', 'byScope', 'byOwner', 'untasked']:
    assert 'table.index.' + field in main_text, field
emit('source-only omitted State fields explicitly reported; complete table field/iteration projections and encodeTable/encodeRest present; Applied runtime actions not invoked for printing')
emit(f'baseline bytes={len(base)} sha256={digest(base)} gitblob={blob(base)} mode=0444')
emit(f'prefix-byte-equality true bytes={boundary} sha256={digest(prefix)} original-main-line=7008')
emit(f'candidate-byte-equality-to-V2 true bytes={len(candidate)} sha256={digest(candidate)} candidate-first-line=7008')
emit(f'overlay bytes={len(full)} sha256={digest(full)} gitblob={blob(full)} main-line={full[:full.index(marker)].count(bytes([10])) + 1}')
emit('suffix-byte-equality candidate.lean + newline + main.lean true; no fixed-route fixture appended')
emit('source-only direct candidate call count=1; no runSystem/reference search/fallback; pulse cleared before completed progress addition')
text = base.decode()
assert text.count('({name := "markReadBeforeAdmit", markReadBeforeAdmit := true}, "holdReadMark", [3]),') == 1
assert text.count('{name := "holdReadMark", programs := #[#[], #[]], continuations := #[#[.fetch 1], #[.fetch 0]], roots := #[0, 1],\n    cells := #[{key := 0, slot := 2}, {key := 0, inputs := [0]}], prune := false},') == 1
emit('source-literals fixed-holdReadMark=1 designated-control-holdReadMark-property3=1; runtime uniqueness guards NOT EXECUTED')

members = subprocess.check_output(['tar', '--zstd', '-tf', str(archive)], text=True).splitlines()
matching = [name for name in members if name.removeprefix('./') == 'tests/storeOnceModel__layerqual.1.log']
assert len(matching) == 1, matching
member = matching[0]
record = subprocess.check_output(['tar', '--zstd', '-xOf', str(archive), member])
assert len(record) == 11390
assert digest(record) == 'f00a0ce98dba24da067e3d03b3a6674f31d23a1c11aa3f00177d5b06aff93c13'
create('reference/storeOnceModel__layerqual.1.log', record)
create('reference/layerqual-repaired-v1-result.md', (model / 'layerqual-repaired-v1-result.md').read_bytes())
create('reference/route-loop-reference-evidence.json', (model / 'route-loop-reference-evidence.json').read_bytes())
lines = record.decode().splitlines()
terminals = [(i + 1, line) for i, line in enumerate(lines) if line.startswith('layerqual-terminal ')]
assert len(terminals) == 1
terminal_line, terminal = terminals[0]
expected_counts = {'states': 77553, 'transitions': 243872, 'paths': 328172267912461338,
                   'completeEnds': 344, 'stuckEnds': 0, 'compared': 71984, 'secondNames': 0}
expected_writes = [90, 534, 28853, 13464, 13466, 15436, 7293, 90, 15346, 0, 18776, 5722, 9329, 7661, 4938]
for field, number in expected_counts.items():
    saved_field = 'differential' if field == 'compared' else field
    found = re.search(r'\b' + saved_field + r'=(\d+)\b', terminal)
    assert found and int(found.group(1)) == number
    literal = f'("{field}", stats.{field}, {number})'
    assert literal in main_text, literal
saved_writes = [int(n) for n in re.search(r'writes=#\[([^]]+)\]', terminal).group(1).split(', ')]
assert saved_writes == expected_writes
assert 'let expectedWrites : Array Nat := #[' + ', '.join(map(str, expected_writes)) + ']' in main_text
provided = json.loads((model / 'route-loop-reference-evidence.json').read_bytes())
assert provided['terminal'] == terminal and provided['expected_writes'] == expected_writes
assert provided['case_sha256'] == digest(record) and provided['archive_sha256'] == digest(archive.read_bytes())
create('reference/provenance.txt', f'archive {archive}\narchive-sha256 {digest(archive.read_bytes())}\nmember {member}\nlog-bytes {len(record)}\nlog-sha256 {digest(record)}\nterminal-line {terminal_line}\nterminal {terminal}\nsemantic-counts {json.dumps(expected_counts, sort_keys=True)}\nwrites {json.dumps(expected_writes)}\nThis is saved full-State evidence, not a candidate result. No reference rerun occurred.\n')
emit(f'saved-reference archive-sha256={digest(archive.read_bytes())} member={member} log-bytes={len(record)} log-sha256={digest(record)} terminal-line={terminal_line}')
emit('data-extraction only: all seven saved semantic scalars and complete writes array match the brief and native assertion literals; no Lean evaluation')

main_diff = delta(text, full.decode(), 'a/' + source, 'b/' + target)
assert main_diff.count('\n@@') == 1
create('main-only.diff', main_diff)
copy_patch = (f'diff --git a/{source} b/{target}\ncopy from {source}\ncopy to {target}\n'
              f'index {blob(base)}..{blob(full)} 100644\n' + main_diff)
create('patch-04-routeloop-main-only.patch', copy_patch)
harness_patch = ''
for name in ['test.sh', 'clean.sh']:
    old_harness = (v2 / 'overlay/tests/lake/tests/storeOnceModel/routequal' / name).read_text()
    new_harness = old_harness.replace('routequal', 'routeloop').replace('scope=fixed-route-representation', 'scope=single-case-candidate-loop-qualification')
    if name == 'test.sh':
        default = 'export STORE_ONCE_MODEL_ROUTEQUAL="${STORE_ONCE_MODEL_ROUTEQUAL-fixed-routes}"\n'
        assert new_harness.count(default) == 1
        new_harness = new_harness.replace(default, '')
        new_harness = new_harness.replace('completion=see-routeloop-terminal',
            'completion=see-routeloop-terminal scope=single-case-candidate-loop-qualification whole-issue-pass=false')
        assert 'STORE_ONCE_MODEL_' not in new_harness
        assert 'TMPDIR=' not in new_harness.replace('TMPDIR=%s', '')
        assert 'leanc -O3 -o work/routeloop work/Test.c work/ReservationTable.c' in new_harness
        assert 'export LEAN_PATH="$PWD/work/lean${LEAN_PATH:+:$LEAN_PATH}"' in new_harness
        assert 'report-temp-storage df -B1 --output=source,fstype,size,used,avail,target "$TMPDIR"' in new_harness
    relative = 'tests/lake/tests/storeOnceModel/routeloop/' + name
    create('overlay/' + relative, new_harness, 0o755)
    patch = delta('', new_harness, '/dev/null', 'b/' + relative)
    harness_patch += f'diff --git a/{relative} b/{relative}\nnew file mode 100755\n' + patch
create('patch-05-routeloop-harness.patch', harness_patch)
create('overlay.patch', copy_patch + harness_patch)
for label, prior, prior_name in [('v2-routequal', v2, 'routequal'), ('old-layerqual', old, 'layerqual')]:
    prior_dir = prior / 'overlay/tests/lake/tests/storeOnceModel' / prior_name
    new_dir = root / 'overlay/tests/lake/tests/storeOnceModel/routeloop'
    create('entry-vs-' + label + '.diff', delta((prior / 'main.lean').read_text(), main_text,
           'a/' + prior.name + '/main.lean', 'b/' + root.name + '/main.lean'))
    create('source-vs-' + label + '.diff', delta((prior_dir / 'Test.lean').read_text(), full.decode(),
           'a/tests/lake/tests/storeOnceModel/' + prior_name + '/Test.lean', 'b/' + target))
    differences = ''
    for name in ['test.sh', 'clean.sh']:
        differences += delta((prior_dir / name).read_text(), (new_dir / name).read_text(),
            'a/tests/lake/tests/storeOnceModel/' + prior_name + '/' + name,
            'b/tests/lake/tests/storeOnceModel/routeloop/' + name)
    create('harness-vs-' + label + '.diff', differences)
assert (root / 'candidate.lean').read_bytes() == candidate
assert S_IMODE((root / 'candidate.lean').stat().st_mode) == 0o444
assert S_IMODE((root / 'base' / source).stat().st_mode) == 0o444
assert S_IMODE((root / 'overlay' / target).stat().st_mode) == 0o644
for name in ['test.sh', 'clean.sh']:
    assert S_IMODE((root / 'overlay' / Path(target).parent / name).stat().st_mode) == 0o755
    assert (root / 'overlay' / Path(target).parent / 'clean.sh').read_bytes() == (v2 / 'overlay/tests/lake/tests/storeOnceModel/routequal/clean.sh').read_bytes()
emit('modes baseline/candidate/reference/patches=0444 full-Test=0644 native-test/clean=0755')
emit('harness V2 package-less runtime/Test olean+C, work/lean first, same-order leanc -O3 once, phase statuses/signals/exit propagation and inherited TMPDIR/df preserved; selector default removed')
emit('six exact entry/full-source/harness deltas emitted against V2 routequal and old layerqual; clean byte-identical to both')
entry_v1_delta = delta((v1 / 'main.lean').read_text(), main_text,
                       'a/' + v1.name + '/main.lean', 'b/' + root.name + '/main.lean')
assert not [line for line in entry_v1_delta.splitlines() if line.startswith('-') and not line.startswith('---')]
create('entry-vs-v1.diff', entry_v1_delta)
create('source-vs-v1.diff', delta((v1 / 'overlay' / target).read_text(), full.decode(),
       'a/' + v1.name + '/' + target, 'b/' + root.name + '/' + target))
for name, artifact in [('source-report.md', 'report-vs-v1.diff'), ('construct.py', 'constructor-vs-v1.diff')]:
    create(artifact, delta((v1 / name).read_text(), (root / name).read_text(),
           'a/' + v1.name + '/' + name, 'b/' + root.name + '/' + name))
for relative in ['candidate.lean', 'base/' + source, 'reference/storeOnceModel__layerqual.1.log',
                 'patch-05-routeloop-harness.patch', 'overlay/tests/lake/tests/storeOnceModel/routeloop/test.sh',
                 'overlay/tests/lake/tests/storeOnceModel/routeloop/clean.sh']:
    assert (root / relative).read_bytes() == (v1 / relative).read_bytes(), relative
v1_after = {path.relative_to(v1): (digest(path.read_bytes()), S_IMODE(path.stat().st_mode))
            for path in v1.rglob('*') if path.is_file()}
assert v1_before == v1_after
create('v1-preservation.tsv', 'mode\tsha256\tpath\n' + ''.join(
    f'{mode:04o}\t{hashed}\t{path}\n' for path, (hashed, mode) in sorted(v1_after.items())))
emit(f'v1-preserved files={len(v1_after)} all-bytes-and-modes-unchanged=true root={v1}')
emit('v1-entry-delta additions-only=true; candidate/prefix/native-harness/reference unchanged; reporting correction only')
for path, wanted in inputs.items():
    assert digest(path.read_bytes()) == wanted, str(path)
emit('all-read-input-hashes-rechecked-unchanged true')
emit('PATCH APPLICATION/APPLICABILITY NOT RUN; no compiler, syntax/type check, lint, formatter, model/search/fixture, render, queue, CI/cluster, commit, push or subagent')
emit('UNCOMPILED / UNEXECUTED / FIT UNASSESSED; source/data facts only')
create('mechanical-evidence.txt', f'Command: python3 {Path(__file__).resolve()}\nScope: source/data construction, saved archive extraction, byte/hash/diff/mode assertions only.\n\n' + '\n'.join(log) + '\n')
manifest = []
modes = ['mode\tsha256\tpath\n']
for path in sorted(root.rglob('*')):
    if not path.is_file():
        continue
    relative = path.relative_to(root)
    mode = S_IMODE(path.stat().st_mode)
    hashed = digest(path.read_bytes())
    manifest.append(f'{hashed}  {relative}\n')
    modes.append(f'{mode:04o}\t{hashed}\t{relative}\n')
create('SHA256SUMS', ''.join(manifest))
create('artifact-manifest.tsv', ''.join(modes))
print(f'manifest-sha256 {digest((root / "SHA256SUMS").read_bytes())} SHA256SUMS')
print(f'manifest-sha256 {digest((root / "artifact-manifest.tsv").read_bytes())} artifact-manifest.tsv')
