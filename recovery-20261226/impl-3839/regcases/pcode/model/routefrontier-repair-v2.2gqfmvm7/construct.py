#!/usr/bin/env python3
# Copyright (c) 2026 Lean FRO. All rights reserved.
from difflib import unified_diff
from hashlib import sha1, sha256
from pathlib import Path
import re
from stat import S_IMODE

root = Path(__file__).resolve().parent
model = root.parent
pcode = model.parent
workspace = Path('/legion/workspaces/sjawhar/lean4/linux-3839')
previous = model / 'keptown-entry-source.ppH1bW'
source = 'tests/lake/tests/storeOnceModel/Test.lean'
target = 'tests/lake/tests/storeOnceModel/routequal/Test.lean'
base_path = model / 'livebelow-entry-source.XnVf49/base' / source
brief = pcode / 'brief-route-frontier-source.md'
checklist = model / 'route-frontier-equivalence-obligations.md'
witness = root / 'tests/storeOnceModel__layerqual.1.log'
archive = pcode.parent.parent / 'gate-runtime/pool-state/lbp-l22-laketests-full-20261225t233633z-2e7767/out/record.tar.zst'
expected = {
    base_path: 'a3b3a5382fe9da200b7b58fb55e4489c755e7eb3790718262655ddff63fd7497',
    pcode.parent.parent / 'final-stack-diff.patch': '09c60f5df6ae60209202383c36c31029669d119f6840e62614c7a5fb952014d2',
    pcode / 'runtime/patches/patch-02-runtime-v8.patch': 'f3fc4d8258cc5fdc896a4f26523a631ccc02e112b39b3b171e3ca2e5ddf58817',
    model / 'patches-v/patch-03-model-v8-55b189bf.patch': '55b189bfd6abdf1f2044bf6c5bb259b9bb327633a962f6f1b62503336ab792bb',
    previous / 'construct.py': '9e75ae98d6142abbe948e5c01c28ab77d45b33e2dab6eb967e90ac6ee9107306',
    previous / 'main.lean': '911f08ec4228e46f96431e7b5e6f93677d61de6c647fd92456a3303c73ef6c53',
    previous / 'overlay/tests/lake/tests/storeOnceModel/keptown/test.sh': 'b20dc4a7558c100f5ebf6eb04f9ca296bc07bb5e18c1609c87edc0ef8786722d',
    previous / 'overlay/tests/lake/tests/storeOnceModel/keptown/clean.sh': '3e8a4ee55d8b3c8f7fd246e3cacfd8249741ea78c4bd49848b8df7f69f2b014e',
}
read_only = [brief, checklist, previous / 'source-report.md', workspace / 'tests/README.md',
             workspace / 'tests/lake/tests/common.sh', workspace / 'src/lake/Lake/Build/ReservationTable.lean', witness]
log = []

def digest(data):
    return sha256(data).hexdigest()

def blob(data):
    return sha1(f'blob {len(data)}\0'.encode() + data).hexdigest()

def emit(text):
    print(text)
    log.append(text)

def create(relative, content, mode=0o644):
    path = root / relative
    path.parent.mkdir(parents=True, exist_ok=True)
    data = content.encode() if isinstance(content, str) else content
    if path.exists() and S_IMODE(path.stat().st_mode) == 0o444:
        assert path.read_bytes() == data, f'refusing changed immutable payload: {relative}'
    elif not path.exists() or path.read_bytes() != data:
        path.write_bytes(data)
    path.chmod(mode)
    return path

for path, wanted in expected.items():
    actual = digest(path.read_bytes())
    assert actual == wanted, (str(path), wanted, actual)
    emit(f'input-sha256 {actual} {path}')
inputs = {path: digest(path.read_bytes()) for path in [*expected, *read_only]}
for path in read_only:
    emit(f'read-input-sha256 {inputs[path]} {path}')

base = base_path.read_bytes()
boundary = base.index(b'def main : IO Unit := do\n')
assert boundary == 401882
assert blob(base) == '1c6bdec31a955a42cc7b2fa7e079f1b4369521e3'
prefix = base[:boundary]
assert digest(prefix) == 'cf13416df43ba9d52d7136d6d8555e3230775ec795ece40c67d79aad74b98cf6'
create('base/' + source, base, 0o444)
create('baseline-identity.txt', f'SHA256 {digest(base)}\nGit-blob {blob(base)}\nbytes {len(base)}\nprefix-bytes {boundary}\nprefix-SHA256 {digest(prefix)}\nsource {base_path}\n', 0o444)

candidate = (root / 'candidate.lean').read_text()
fixture = (root / 'fixture.lean').read_text()
main = (root / 'main.lean').read_text()
open_block = candidate.split('structure Open where\n', 1)[1].split('\nabbrev Layer', 1)[0]
assert open_block == '  paths : Nat\n  parent : UInt64\n  route : ByteArray\n'
assert candidate.count('structure ') == 1
assert candidate.count('Std.HashMap') == 1
assert 'abbrev Layer := Std.HashMap MemoKey Open' in candidate
assert 'Array Layer' in candidate
for forbidden in ['ModelTable', 'Array State', 'IO.Ref State', 'HashMap MemoKey State', 'rebuild',
                  'replayRoute', 'parallelCounterexample', 'decodeRest', 'packRest', 'unsafe', 'extern']:
    assert forbidden not in candidate, forbidden
assert 'let source := {state with log := #[], secondNames := 0}' in candidate
assert 'checkState sys impl decodeCheck true state key' in candidate
assert 'found.property == violation.property && found.message == violation.message && found? == step?' in candidate
assert 'unless state.memoKey == key' in candidate and 'unless state.rank == rank' in candidate
assert 'unless parent == entry.parent' in candidate
for forbidden in ['runSystem', 'runReplays', 'exploreLayered', 'exploreParallel', '#eval']:
    assert forbidden not in fixture + main, forbidden
assert 'RouteQualification.run pulse' in main
assert 'STORE_ONCE_MODEL_ROUTEQUAL' in main
assert candidate.count('namespace RouteFrontier') == fixture.count('namespace RouteQualification') == 1
emit('structural-source-only Open fields exactly Nat paths, UInt64 parent, ByteArray route; Layer=HashMap MemoKey Open')
emit('structural-source-only no per-key State/ModelTable/closure/cache field; transient reconstruction State and moves only')
emit('structural-source-only original decoder/packed/parallel paths not referenced by candidate; fixture/main invoke no search or replay battery')
emit('structural-source-only checks are text/field checks, not type checking or a heap-retention proof')

suffix = candidate + '\n' + fixture + '\n' + main
create('suffix.lean', suffix)
full = prefix + suffix.encode()
create('overlay/' + target, full)
assert full[:boundary] == base[:boundary]
assert full[boundary:] == (root / 'suffix.lean').read_bytes()
assert full.count(b'def main : IO Unit := do\n') == base.count(b'def main : IO Unit := do\n') == 1
assert b'#eval' not in full
emit(f'baseline bytes={len(base)} sha256={digest(base)} gitblob={blob(base)} mode=0444')
emit(f'prefix-equality true bytes={boundary} sha256={digest(prefix)} original-main-line=7008')
emit(f'overlay bytes={len(full)} sha256={digest(full)} gitblob={blob(full)} main-declarations=1')
emit('suffix-equality candidate.lean + newline + fixture.lean + newline + main.lean true')

kept = re.search(r'  \{system := "holdCloseKeptOwn",\n   schedule := (.*?)\}\]', base.decode(), re.S)
assert kept
kept_steps = re.findall(r'\((\d+), (\d+), \.(\w+)\)', kept.group(1))
create('KeptOwn-saved-replay.txt', kept.group(0) + '\n')
system = (b'  {name := "holdCloseKeptOwn", programs := #[#[], #[], #[]], continuations := #[#[.fetch 1], #[.fetch 0], #[]],\n'
          b'    roots := #[0, 1, 2],\n'
          b'    cells := #[{key := 0, slot := 2}, {key := 2, inputs := [0]}, {key := 0}, {key := 0, inputs := [0]}],\n'
          b'    prune := false}')
assert base.count(system) == 1
create('original-system.txt', system)
emit(f'saved-KeptOwn-schedule steps={len(kept_steps)} source-lines=6920-6928 unchanged-selection=true')
record = witness.read_text()
recorded_steps = re.findall(r'^  (\d+)\. \{ actor := (\d+), kind := (\d+), pc := PC\.(\w+) \}', record, re.M)
assert [int(n) for n, *_ in recorded_steps] == list(range(1, 32))
control_block = fixture.split('private def controlSchedule : List Step :=\n', 1)[1].split('\nprivate def violationFixture', 1)[0]
control_steps = re.findall(r'\((\d+), (\d+), \.(\w+)\)', control_block)
assert control_steps == [(a, k, pc) for _, a, k, pc in recorded_steps]
assert 'property 3: a closing join or fetch missed its live join cycle' in record
create('control-record-provenance.txt', f'archive {archive}\nmember ./tests/storeOnceModel__layerqual.1.log\nextracted-log-sha256 {digest(witness.read_bytes())}\nfixed-steps 31\nproperty 3\nmessage a closing join or fetch missed its live join cycle\noptional-Step none is inferred from checkState/movesOf error path and asserted, not observed by this construction\n')
emit(f'control-schedule-byte-source-comparison steps=31 exact-Step-triples=true log-sha256={digest(witness.read_bytes())}')

main_diff = ''.join(unified_diff(base.decode().splitlines(keepends=True), full.decode().splitlines(keepends=True),
                                fromfile='a/' + source, tofile='b/' + target))
assert main_diff.count('\n@@') == 1
create('main-only.diff', main_diff)
copy_patch = (f'diff --git a/{source} b/{target}\ncopy from {source}\ncopy to {target}\n'
              f'index {blob(base)}..{blob(full)} 100644\n' + main_diff)
create('patch-04-routequal-main-only.patch', copy_patch)
harness_patch = ''
harness_diff = ''
for name in ['test.sh', 'clean.sh']:
    old = (previous / 'overlay/tests/lake/tests/storeOnceModel/keptown' / name).read_text()
    new = old.replace('keptown', 'routequal').replace('system=holdCloseKeptOwn', 'scope=fixed-route-representation')
    if name == 'test.sh':
        anchor = 'run_phase routequal-executable work/routequal\n'
        assert new.count(anchor) == 1
        new = new.replace(anchor, 'export STORE_ONCE_MODEL_ROUTEQUAL="${STORE_ONCE_MODEL_ROUTEQUAL-fixed-routes}"\n' + anchor)
        assert 'TMPDIR=' not in new.replace('TMPDIR=%s', '')
        assert 'leanc -O3 -o work/routequal work/Test.c work/ReservationTable.c' in new
        assert 'report-temp-storage df -B1 --output=source,fstype,size,used,avail,target "$TMPDIR"' in new
    relative = 'tests/lake/tests/storeOnceModel/routequal/' + name
    create('overlay/' + relative, new, 0o755)
    patch = ''.join(unified_diff([], new.splitlines(keepends=True), fromfile='/dev/null', tofile='b/' + relative))
    harness_patch += f'diff --git a/{relative} b/{relative}\nnew file mode 100755\n' + patch
    harness_diff += ''.join(unified_diff(old.splitlines(keepends=True), new.splitlines(keepends=True),
        fromfile='a/tests/lake/tests/storeOnceModel/keptown/' + name, tofile='b/' + relative))
create('harness-vs-keptown.diff', harness_diff)
create('patch-05-routequal-harness.patch', harness_patch)
create('overlay.patch', copy_patch + harness_patch)
assert S_IMODE((root / 'base' / source).stat().st_mode) == 0o444
assert S_IMODE((root / 'overlay' / target).stat().st_mode) == 0o644
for name in ['test.sh', 'clean.sh']:
    assert S_IMODE((root / 'overlay' / Path(target).parent / name).stat().st_mode) == 0o755
emit('checked-actual-modes baseline=0444 full-Test=0644 native-harness=0755 clean=0755')
emit('harness package-less native runtime/Test olean+C route and same-order leanc -O3 preserved; phase propagation preserved; TMPDIR unchanged')
emit('patches constructed only; no patch application or applicability check')
for path, wanted in inputs.items():
    assert digest(path.read_bytes()) == wanted, str(path)
emit('all-read-input-hashes-rechecked-unchanged true')
emit('UNCOMPILED / UNEXECUTED / FIT UNASSESSED; no shell syntax, patch, model, fixture or harness invocation')
create('mechanical-evidence.txt', f'Command: python3 {Path(__file__).resolve()}\nOnly source/data construction and byte/field/hash/mode assertions.\n\n' + '\n'.join(log) + '\n')
manifest = []
modes = ['mode\tsha256\tpath\n']
for path in sorted(root.rglob('*')):
    if not path.is_file() or path.name in ['SHA256SUMS', 'artifact-manifest.tsv']:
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
