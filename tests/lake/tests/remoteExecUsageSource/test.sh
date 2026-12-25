#!/usr/bin/env bash
# Copyright (c) 2026 Theorem Labs. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh
source ../remoteExec/usage-source.sh

# Change the checkout after Lake has staged its inputs and restore the bytes
# and mtime before Lake receives the worker's answer.
barrier_race() (
  local label=$1 tree=$2 barrier="$W/$1.barrier" pid rc=0
  shift 2
  (
    export FAKE_INPUT_BARRIER="$barrier" FAKE_INPUT_BARRIER_TARGET=T.B
    export FAKE_ANSWER_BARRIER="$barrier" FAKE_ANSWER_BARRIER_TARGET=T.B
    if [ "${SOURCE_RACE_REFERENCE:-0}" = 1 ]; then
      LAKE_REMOTE_EXEC=grpc://fake:1 LAKE_REMOTE_EXEC_FALLBACK=fail \
        LAKE_REMOTE_EXEC_CLIENT="$HERE/../remoteExec/fake_lean_remote.py" \
        FAKE_VERIFY_COMPILER="$LAKE_REMOTE_EXEC_SYSROOT/bin/lean" \
        FAKE_LOG="$W/$label.requests" LAKE_REMOTE_EXEC_LOG="$W/$label.jsonl" build_at "$label" "$tree" "$@"
    else
      remote_build "$label" "$tree" "$@"
    fi
  ) &
  pid=$!
  trap 'touch "$barrier.go" "$barrier.answer"; wait "$pid" || true' EXIT
  await_marker "$pid" "$label" test -e "$barrier.ready"
  cp "$tree/B.rewritten" "$tree/T/B.lean"
  touch "$barrier.go"
  await_marker "$pid" "$label" test -e "$barrier.ran"
  cp -p "$tree/B.first" "$tree/T/B.lean"
  touch "$barrier.answer"
  wait "$pid" || rc=$?
  trap - EXIT
  exit "$rc"
)

# Check how each request represented the two aliases of the compiler's source.
source_forms() {
  "$PYTHON" - "$W/$1.requests" "$2" "$3" "${4:-native}" <<'PY'
import json, sys
from pathlib import Path

log, target, tree, transport = sys.argv[1:]
source = target.replace('.', '/') + '.lean'
src = 'src/' + source
for row in map(json.loads, Path(log).read_text().splitlines() if Path(log).exists() else []):
    if row.get('method') != 'run' or row['params']['target'] != target:
        continue
    req = row['params']
    inputs = [item for item in req['inputs'] if item['rel'] in (src, source)]
    assert sorted(i['rel'] for i in inputs) == sorted((src, source)), (target, inputs)
    assert all(i.get('path') and not i.get('digest') for i in inputs), (target, inputs)
    if transport == 'native':
        checkout = (Path(tree) / source).resolve()
        assert all(Path(i['path']).is_absolute() and Path(i['path']).resolve() != checkout
                   for i in inputs), (checkout, inputs)
    assert not any(i['rel'] in (src, source) for i in req.get('files', [])), req
    assert './' + source in req['argv'], req['argv']
    print('path')
PY
}

# Report the executable bit of the source in each action of the target in the fake's action log, where the source's
# digest must be that of its bytes.
source_executable() {
  "$PYTHON" - "$W/$1.requests.actions" "$2" "$3" <<'PY'
import hashlib, json, sys
from pathlib import Path

log, target, tree = sys.argv[1:]
source = target.replace('.', '/') + '.lean'
data = (Path(tree) / source).read_bytes()
for act in map(json.loads, Path(log).read_text().splitlines()):
    if './' + source not in act['argv']:
        continue
    # The source under both of its names (`remoteClientSrcPath`), with one digest and executable bit
    found = [item for item in act['inputs'] if item[0] in ('src/' + source, source)]
    assert sorted(item[0] for item in found) == sorted(['src/' + source, source]), (target, found)
    assert {item[1] for item in found} == {f'{hashlib.sha256(data).hexdigest()}/{len(data)}'}, (target, found)
    assert len({item[2] for item in found}) == 1, (target, found)
    print(str(found[0][2]).lower())
PY
}

check_lines() {
  local label=$1
  shift
  test_cmd "$PYTHON" "$HERE/../remoteExec/lines_check.py" "$W/$label.jsonl" "$@"
}

recompile_after_edit() {
  local label=$1 tree=$2
  unused_edit "$tree"
  remote_build "$label" "$tree" T.B:elabArts
  test_cmd_eq $'executed T.A\nexecuted T.B' remote_results "$label"
}

# compare_fresh_b TREE LABEL: TREE's B, and every usage store entry of B, holds the `.olean` of a fresh compile of B's
# first source in a copy of the tree
compare_fresh_b() {
  local tree=$1 label=$2 reference="$W/$2-reference"
  copy_source_reference "$tree" "$reference"
  LAKE_CACHE_DIR="$reference.cache" FAKE_CAS="$reference.cas" remote_build "$label-reference" "$reference" T.B:elabArts
  test_cmd cmp "$tree/$OUT/B.olean" "$reference/$OUT/B.olean"
  entries_bind_olean T.B "$reference/$OUT/B.olean"
}

# The worker still reads the original input snapshot. Moving the checkout
# stamp before publication must reject even a compile of those original bytes.
(
  echo 'race of a source sent by path, compared with the release Lake'
  export LAKE_CACHE_DIR="$W/race.cache" FAKE_CAS="$W/race.cas"
  tree="$W/race"
  make_source_race "$tree"
  status=0
  barrier_race race "$tree" T.B:elabArts || status=$?
  test_exp "$status" = 1
  test_cmd_eq path source_forms race T.B "$tree"
  test_cmd_eq false source_executable race T.B "$tree"
  no_match_text 'compiled rewritten B' "$W/race.out"
  match_text 'T/B.lean: source file was modified during the build' "$W/race.out"
  if [ -z "${C_SOURCE_REFERENCE_LAKE:-}" ]; then
    echo 'REFERENCE NOT RUN: the comparison of the race requires C_SOURCE_REFERENCE_LAKE (release Lake)'
  else
    test_exp -x "$C_SOURCE_REFERENCE_LAKE"
    release="$W/race-release"
    make_source_race "$release"
    reference_status=0
    SOURCE_RACE_REFERENCE=1 LAKE="$C_SOURCE_REFERENCE_LAKE" LAKE_CACHE_DIR="$release.cache" FAKE_CAS="$release.cas" \
      barrier_race race-release "$release" T.B:elabArts || reference_status=$?
    test_exp "$reference_status" = 0
    test_cmd_eq path source_forms race-release T.B "$release" reference
    match_text 'compiled rewritten B' "$W/race-release.out"
    for ext in olean ilean; do test_cmd cmp "$tree/$OUT/A.$ext" "$release/$OUT/A.$ext"; done
    test_cmd cmp "$tree/.lake/build/ir/T/A.c" "$release/.lake/build/ir/T/A.c"
  fi
  check_lines race --modules T.A,T.B --expect 'T.B:result=error,code=source-changed'
  test_exp ! -e "$tree/$OUT/B.trace"
  test_exp ! -e "$tree/$OUT/B.olean"
  assert_no_source_key T.B
  check_preserved_source "$tree"
  recompile_after_edit race-edit "$tree"
  compare_fresh_b "$tree" race-edit
)

# The replacement reaches B before Lake prepares the request, not just before the fake reads the source, and B's
# compile puts the first source back with `cp -p`: Lake finds the source's stamp moved and fails the build, with no
# usage store entry of B.
(
  echo 'race before Lake prepared the request for B'
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  export LAKE_CACHE_DIR="$W/race-before-request.cache" FAKE_CAS="$W/race-before-request.cas"
  tree="$W/race-before-request"
  make_import_race "$tree" -p
  status=0
  remote_build race-before-request "$tree" T.B:elabArts || status=$?
  test_exp "$status" = 1
  match_text 'T/B.lean: source file was modified during the build' "$W/race-before-request.out"
  assert_no_source_key T.B
  test_exp ! -e "$tree/$OUT/B.trace"
  match_text 'compiled rewritten B' "$W/race-before-request.out"
  test_exp ! -e "$tree/armed"
  check_preserved_source "$tree"
  "$PYTHON" - "$LAKE_CACHE_DIR" "$tree/$OUT/A.trace" <<'PY'
import json, sys
from pathlib import Path

cache, trace_path = map(Path, sys.argv[1:])
trace = json.loads(trace_path.read_text())
mappings = sorted(p.stem for p in (cache / 'outputs').rglob('*.json'))
assert mappings == [trace['depHash']], ('only A may have a mapping', mappings)
PY
  usage_has_entry "$(usage_store)" T.A
  recompile_after_edit race-before-request-edit "$tree"
  compare_fresh_b "$tree" race-before-request-edit
  test_cmd_eq path source_forms race-before-request T.B "$tree"
)

# An executable B and a plain A each go by path, and B's input keeps its executable bit. Both compiles get a usage
# store entry and a trace, -o names both, and an unused edit of A keeps B.
(
  echo 'executable and plain sources go by path'
  export LAKE_CACHE_DIR="$W/exec.cache" FAKE_CAS="$W/exec.cas"
  tree="$W/exec"
  make_chain "$tree"
  chmod +x "$tree/T/B.lean"
  remote_build exec "$tree" T.A T.B -o "$W/exec.outputs.jsonl"
  for mod in T.A T.B; do test_cmd_eq path source_forms exec "$mod" "$tree"; done
  test_cmd_eq false source_executable exec T.A "$tree"
  test_cmd_eq true source_executable exec T.B "$tree"
  for mod in A B; do
    usage_has_entry "$(usage_store)" "T.$mod"
    test_exp -f "$tree/$OUT/$mod.trace"
  done
  "$PYTHON" - "$W/exec.outputs.jsonl" <<'PY'
import json, sys
from pathlib import Path

lines = [json.loads(line) for line in Path(sys.argv[1]).read_text().splitlines()]
assert len(lines[1:]) == 2, ('both modules are exported', lines[1:])
PY
  cp "$tree/$OUT/B.olean" "$W/exec-B.olean"
  unused_edit "$tree"
  remote_build exec-edit "$tree" T.B:elabArts
  test_cmd_eq $'executed T.A\nkept T.B' remote_results exec-edit
  test_cmd usage_kept "$(decisions exec-edit)" T.B
  test_cmd cmp "$W/exec-B.olean" "$tree/$OUT/B.olean"
)

# An ordinary seed leaves outputs for B. Its native promotion races with a
# checkout edit before publication, so the importer never reaches Execute.
(
  echo 'race B during a promotion for C'
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  export LAKE_CACHE_DIR="$W/race-promotion.cache" FAKE_CAS="$W/race-promotion.cas"
  tree="$W/race-promotion"
  make_source_race "$tree"
  printf 'import T.B\n/-! A transitive dependency of C. -/\ndef w : Nat := b\n' > "$tree/T/W.lean"
  build_at race-promotion-seed "$tree" T.W:elabArts
  usage_has_entry "$(usage_store)" T.B
  (cd "$tree/$OUT" && sha256sum B.*) > "$W/race-promotion-seed.sums"
  cat > "$tree/T/C.lean" <<'LEAN'
import T.B
import T.W
/-! The importer must see B's first source, not the replacement written during promotion. -/
example : b = 2 := rfl
def c : Nat := b + w
LEAN
  test_exp -s "$W/race-promotion-seed.sums"
  status=0
  barrier_race race-promotion "$tree" T.C:elabArts || status=$?
  test_exp "$status" = 1
  match_text 'promoting T.B: T/B.lean: source file was modified during the build' "$W/race-promotion.out"
  check_preserved_source "$tree"
  check_lines race-promotion --modules T.A,T.B,T.W,T.C --expect 'T.C:result=error,code=request'
  test_cmd_eq $'T.A\nT.B' run_targets race-promotion
  test_cmd diff "$W/race-promotion-seed.sums" <(cd "$tree/$OUT" && sha256sum B.*)
  test_cmd_eq path source_forms race-promotion T.B "$tree"
  test_cmd_eq false source_executable race-promotion T.B "$tree"
  compare_fresh_b "$tree" race-promotion
)

# Lake reads a source as UTF-8 text before it builds the module, so a source that is not UTF-8 fails
# before any request: it never reaches the service, and gets no store entry and no trace.
(
  echo 'a source that is not UTF-8 is never sent'
  export LAKE_CACHE_DIR="$W/not-utf8.cache" FAKE_CAS="$W/not-utf8.cas"
  tree="$W/not-utf8"
  make_chain "$tree"
  cp "$tree/T/B.lean" "$tree/B.utf8"
  printf -- '-- \377\n' >> "$tree/T/B.lean"
  status=0
  remote_build not-utf8 "$tree" T.B:elabArts || status=$?
  test_exp "$status" = 1
  match_text 'containing non UTF-8 data' "$W/not-utf8.out"
  match_text 'error: build failed' "$W/not-utf8.out"
  test_cmd_eq '' source_forms not-utf8 T.B "$tree"
  # The failed build wrote no store entry at all, so none of B
  test_exp ! -e "$(usage_store)/idx"
  test_exp ! -e "$tree/$OUT/B.trace"
  test_exp ! -e "$tree/$OUT/B.olean"
  # Prove the same worker recorder sees this target when its source is valid.
  cp "$tree/B.utf8" "$tree/T/B.lean"
  remote_build utf8-control "$tree" T.B:elabArts
  test_cmd_eq path source_forms utf8-control T.B "$tree"
  usage_has_entry "$(usage_store)" T.B
)
