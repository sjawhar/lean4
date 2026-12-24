#!/usr/bin/env bash
# Copyright (c) 2026 Theorem Labs. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh
source ../remoteExec/usage-source.sh

# Hold B's run before the fake reads its inputs and again before Lake
# receives the answer. The bytes and mtime are back in place by the second release. Exits with the build's status.
barrier_race() (
  local label=$1 tree=$2 barrier="$W/$1.barrier" pid rc=0
  shift 2
  FAKE_INPUT_BARRIER="$barrier" FAKE_INPUT_BARRIER_TARGET=T.B \
    FAKE_ANSWER_BARRIER="$barrier" FAKE_ANSWER_BARRIER_TARGET=T.B \
    remote_build "$label" "$tree" "$@" &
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

# Report the source form of each run of the target, including requests the fake refused. The source is under both of
# its names in the input root, the client's `src/<Module/Path>.lean` first and its path in the package, which `lean`
# reads (`remoteClientSrcPath`): `path` for both by path and no inline entry (an inline entry, which Lake no longer
# sends, fails the check).
source_forms() {
  "$PYTHON" - "$W/$1.requests" "$2" "$3" <<'PY'
import json, os, sys
from pathlib import Path

log, target, tree = sys.argv[1:]
source = target.replace('.', '/') + '.lean'
src = 'src/' + source
for row in map(json.loads, Path(log).read_text().splitlines()):
    if row.get('method') != 'run' or row['params']['target'] != target:
        continue
    inputs = row['params']['inputs']
    rels = [item['rel'] for item in inputs]
    files = [item for item in row['params']['files'] if item['rel'] in (src, source)]
    if files:
        raise AssertionError((target, 'inline source', [f['rel'] for f in files]))
    elif rels[:2] == [src, source] and rels.count(src) == 1 and rels.count(source) == 1 and \
            all(i.get('path') for i in inputs[:2]):
        print('path')
    else:
        raise AssertionError((target, rels, len(files)))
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

# The fake compiles the replacement it reads by path, and the first source is put back with `cp -p` (same bytes and
# modification time) before Lake reads the answer. Lake finds the source's stamp moved (`Module.sourceChanged?`
# compares the whole stamp), discards the outputs and fails the build, as a local compile does: the raced compile gets
# no usage store entry, and the race leaves B's source identity as it was, so an unused edit of A then compiles B
# again, against its first source, and no entry of B holds the raced bytes.
(
  echo 'race of a source sent by path, compared with the release Lake'
  export LAKE_CACHE_DIR="$W/race.cache" FAKE_CAS="$W/race.cas"
  tree="$W/race"
  make_source_race "$tree"
  status=0
  barrier_race race "$tree" T.B:elabArts || status=$?
  test_exp "$status" = 1
  test_cmd_eq path source_forms race T.B "$tree"
  match_text 'compiled rewritten B' "$W/race.out"
  match_text 'T/B.lean: source file was modified during the build' "$W/race.out"
  if [ -z "${C_SOURCE_REFERENCE_LAKE:-}" ]; then
    echo 'REFERENCE NOT RUN: the comparison of the race requires C_SOURCE_REFERENCE_LAKE (release Lake)'
  else
    # The requests are the release Lake's, and A's outputs too (B's outputs are discarded here)
    test_exp -x "$C_SOURCE_REFERENCE_LAKE"
    release="$W/race-release"
    make_source_race "$release"
    LAKE="$C_SOURCE_REFERENCE_LAKE" LAKE_CACHE_DIR="$release.cache" FAKE_CAS="$release.cas" \
      barrier_race race-release "$release" T.B:elabArts
    test_cmd_eq path source_forms race-release T.B "$release"
    check_lines race --modules T.A,T.B --same-as "$W/race-release.jsonl:action"
    for ext in olean ilean; do test_cmd cmp "$tree/$OUT/A.$ext" "$release/$OUT/A.$ext"; done
    test_cmd cmp "$tree/.lake/build/ir/T/A.c" "$release/.lake/build/ir/T/A.c"
    echo 'action digests and the outputs of A match the release Lake'
  fi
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

# Use the outage ordering of remoteExecUsagePromoted and of `row_N15` in remoteExec/cases/native.sh. W imports B,
# so B has already built locally when W brings the fake back. C's service action requires promotions, and the
# promotion of B reads the replacement and finds B's source stamp moved: it writes nothing and fails the build, so no
# module takes the raced B, which keeps the outputs and the entry of its local compile of the first source.
(
  echo 'race B during a promotion for C'
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true LAKE_REMOTE_EXEC_FALLBACK=local
  export LAKE_CACHE_DIR="$W/race-promotion.cache" FAKE_CAS="$W/race-promotion.cas" FAKE_DOWN_FILE="$W/race-promotion.down"
  tree="$W/race-promotion"
  make_source_race "$tree"
  # A compile gets none of Lake's environment (only `LEAN_PATH` and the variables `LAKE_LEAN_ENV` names): W holds the
  # paths of the outage file and of the fake's log
  cat > "$tree/T/W.lean" <<LEAN
import T.B
/-! This local compile brings the fake back after B has compiled. -/
#eval show IO Unit from do
  let down : System.FilePath := "$FAKE_DOWN_FILE"
  if !(← down.pathExists) then return
  IO.FS.removeFile down
  let log : System.FilePath := "$W/race-promotion.requests"
  for _ in [0:1200] do
    if ((← IO.FS.readFile log).splitOn "\"reachable\": true").length > 1 then
      -- The fake logs its answer just before Lake can process it.
      IO.sleep 2000
      return
    IO.sleep 100
  throw (IO.userError "the fake service did not return")
def w : Nat := b
LEAN
  cat > "$tree/T/C.lean" <<'LEAN'
import T.B
import T.W
/-! The importer must see B's first source, not the replacement written during promotion. -/
example : b = 2 := rfl
def c : Nat := b + w
LEAN
  touch "$FAKE_DOWN_FILE"
  status=0
  barrier_race race-promotion "$tree" T.C:elabArts || status=$?
  test_exp "$status" = 1
  match_text 'promoting T.B: T/B.lean: source file was modified during the build' "$W/race-promotion.out"
  check_preserved_source "$tree"
  match_pat '^local T\.B$' <(remote_results race-promotion)
  match_pat '^T\.B$' <(run_targets race-promotion)
  test_cmd_eq path source_forms race-promotion T.B "$tree"
  compare_fresh_b "$tree" race-promotion
)

# Lake reads a source as UTF-8 text before it builds the module, so a source that is not UTF-8 fails
# before any request: it never reaches the service, and gets no store entry and no trace.
(
  echo 'a source that is not UTF-8 is never sent'
  export LAKE_CACHE_DIR="$W/not-utf8.cache" FAKE_CAS="$W/not-utf8.cas"
  tree="$W/not-utf8"
  make_chain "$tree"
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
)
