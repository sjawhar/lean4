#!/usr/bin/env bash
# Copyright (c) 2026 Theorem Labs. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh
source ../remoteExec/usage-source.sh

# R2: hold B's run before the fake reads its inputs and again before Lake
# receives the answer. The bytes and mtime are back in place by the second release.
barrier_race() (
  local label=$1 tree=$2 barrier="$W/$1.barrier" pid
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
  wait "$pid"
  trap - EXIT
)

# Report the source form of each run of the target, including requests the fake refused.
source_forms() {
  "$PYTHON" - "$W/$1.requests" "$2" "$3" <<'PY'
import json, sys
from pathlib import Path

log, target, tree = sys.argv[1:]
source = target.replace('.', '/') + '.lean'
src = 'src/' + source
for row in map(json.loads, Path(log).read_text().splitlines()):
    if row.get('method') != 'run' or row['params']['target'] != target:
        continue
    inputs = row['params']['inputs']
    rels = [item['rel'] for item in inputs]
    files = [item['contents'] for item in row['params']['files'] if item['rel'] == src]
    if len(files) == 1 and src not in rels:
        assert files[0].encode('utf-8') == (Path(tree) / source).read_bytes(), (target, 'inline bytes')
        print('inline')
    elif not files and rels[:1] == [src] and rels.count(src) == 1 and inputs[0].get('path'):
        print('path')
    else:
        raise AssertionError((target, rels, len(files)))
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

compare_fresh_b() {
  local tree=$1 label=$2 reference="$W/$2-reference"
  copy_source_reference "$tree" "$reference"
  LAKE_CACHE_DIR="$reference.cache" FAKE_CAS="$reference.cas" remote_build "$label-reference" "$reference" T.B:elabArts
  test_cmd cmp "$tree/$OUT/B.olean" "$reference/$OUT/B.olean"
}

# S-1: with the cutoff off, the fake compiles the replacement it reads by path.
(
  echo 'S-1: cutoff off, compare the raced build with the release Lake'
  export LAKE_USAGE_CUTOFF=0 LAKE_CACHE_DIR="$W/S-1.cache" FAKE_CAS="$W/S-1.cas"
  tree="$W/S-1"
  make_source_race "$tree"
  barrier_race S-1 "$tree" T.B:elabArts
  test_cmd_eq path source_forms S-1 T.B "$tree"
  match_text 'compiled rewritten B' "$W/S-1.out"
  if [ -z "${C_SOURCE_REFERENCE_LAKE:-}" ]; then
    echo 'REFERENCE NOT RUN: S-1 requires C_SOURCE_REFERENCE_LAKE (release Lake)'
  else
    test_exp -x "$C_SOURCE_REFERENCE_LAKE"
    release="$W/S-1-release"
    make_source_race "$release"
    LAKE="$C_SOURCE_REFERENCE_LAKE" LAKE_CACHE_DIR="$release.cache" FAKE_CAS="$release.cas" \
      barrier_race S-1-release "$release" T.B:elabArts
    test_cmd_eq path source_forms S-1-release T.B "$release"
    check_lines S-1 --modules T.A,T.B --expect '*:result=executed,action=digest,outputs=digests' \
      --same-as "$W/S-1-release.jsonl:action,outputs"
    for mod in A B; do
      for ext in olean ilean; do
        test_cmd cmp "$tree/$OUT/$mod.$ext" "$release/$OUT/$mod.$ext"
      done
      test_cmd cmp "$tree/.lake/build/ir/T/$mod.c" "$release/.lake/build/ir/T/$mod.c"
    done
    echo 'S-1: compiler outputs and action digests match the release Lake'
  fi
)

# S-2: restoring the old bytes and mtime does not restore B's source identity.
(
  echo 'S-2: race after the service received B'
  export LAKE_CACHE_DIR="$W/S-2.cache" FAKE_CAS="$W/S-2.cas"
  tree="$W/S-2"
  make_source_race "$tree"
  barrier_race S-2 "$tree" T.B:elabArts
  assert_no_source_key "$tree/$OUT/B"
  check_preserved_source "$tree"
  recompile_after_edit S-2-edit "$tree"
  compare_fresh_b "$tree" S-2-edit
  test_cmd_eq inline source_forms S-2 T.B "$tree"
  match_text 'B-eval-marker a=1' "$W/S-2.out"
  no_match_text 'compiled rewritten B' "$W/S-2.out"
)

# S-3: the replacement reaches B before Lake prepares the request, not just
# before the fake reads the source. Start without a usage-index entry for B.
(
  echo 'S-3: race before Lake prepared the request for B'
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  export LAKE_CACHE_DIR="$W/S-3.cache" FAKE_CAS="$W/S-3.cas"
  tree="$W/S-3"
  make_import_race "$tree" -p
  remote_build S-3 "$tree" T.B:elabArts
  assert_no_source_key "$tree/$OUT/B"
  test_exp ! -e "$tree/$OUT/B.trace"
  match_text 'compiled rewritten B' "$W/S-3.out"
  test_exp ! -e "$tree/armed"
  check_preserved_source "$tree"
  "$PYTHON" - "$LAKE_CACHE_DIR" "$tree/$OUT/A.trace" <<'PY'
import json, sys
from pathlib import Path

cache, trace_path = map(Path, sys.argv[1:])
trace = json.loads(trace_path.read_text())
mappings = sorted(p.stem for p in (cache / 'outputs').rglob('*.json'))
index = sorted(p.parent.name for p in (cache / 'usage-index').rglob('*.json'))
assert mappings == [trace['depHash']], ('only A may have a mapping', mappings)
assert index == [trace['localHash']], ('only A may have an index entry', index)
PY
  recompile_after_edit S-3-edit "$tree"
  compare_fresh_b "$tree" S-3-edit
  test_cmd_eq path source_forms S-3 T.B "$tree"
)

# S-4: -o must not name the by-path executable input's outputs.
(
  echo 'S-4: executable B is not traced or exported'
  export LAKE_CACHE_DIR="$W/S-4.cache" FAKE_CAS="$W/S-4.cas"
  tree="$W/S-4"
  make_chain "$tree"
  chmod +x "$tree/T/B.lean"
  remote_build S-4 "$tree" T.A T.B -o "$W/S-4.outputs.jsonl"
  test_cmd_eq inline source_forms S-4 T.A "$tree"
  test_cmd_eq path source_forms S-4 T.B "$tree"
  assert_no_source_key "$tree/$OUT/B"
  test_exp ! -e "$tree/$OUT/B.trace"
  test_exp -s "$tree/$OUT/B.olean"
  "$PYTHON" - "$W/S-4.outputs.jsonl" "$(dep_hash "$tree/$OUT/A.trace")" <<'PY'
import json, sys
from pathlib import Path

header, *entries = map(json.loads, Path(sys.argv[1]).read_text().splitlines())
assert isinstance(header, str), header
assert [key for key, _ in entries] == [sys.argv[2]], ('only A may be exported', entries)
PY
  recompile_after_edit S-4-edit "$tree"
)

# S-5: the fake returns INVALID for an inline request for B before it runs the
# action. The accepted path retry must not leave a reusable result.
(
  echo 'S-5: retry an inline source refused with INVALID'
  export FAKE_MODULE_INPUTS=T.B LAKE_CACHE_DIR="$W/S-5.cache" FAKE_CAS="$W/S-5.cas"
  tree="$W/S-5"
  make_chain "$tree"
  remote_build S-5 "$tree" T.B:elabArts
  test_cmd_eq $'inline\npath' source_forms S-5 T.B "$tree"
  test_cmd_eq $'executed T.A\nexecuted T.B' remote_results S-5
  assert_no_source_key "$tree/$OUT/B"
  test_exp ! -e "$tree/$OUT/B.trace"
  recompile_after_edit S-5-edit "$tree"
)

# S-8: use the N15/R7 outage ordering. W imports B, so B has already built
# locally when W brings the fake back. C's service action requires promotions.
(
  echo 'S-8: race B during a promotion for C'
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true LAKE_REMOTE_EXEC_FALLBACK=local
  export LAKE_CACHE_DIR="$W/S-8.cache" FAKE_CAS="$W/S-8.cas" FAKE_DOWN_FILE="$W/S-8.down"
  tree="$W/S-8"
  make_source_race "$tree"
  cat > "$tree/T/W.lean" <<'LEAN'
import T.B
/-! This local compile brings the fake back after B has compiled. -/
#eval show IO Unit from do
  let some down ← IO.getEnv "FAKE_DOWN_FILE" | return
  let down : System.FilePath := down
  if !(← down.pathExists) then return
  IO.FS.removeFile down
  let some log ← IO.getEnv "FAKE_LOG" | throw (IO.userError "missing FAKE_LOG")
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
  barrier_race S-8 "$tree" T.C:elabArts
  assert_no_source_key "$tree/$OUT/B"
  check_preserved_source "$tree"
  test_cmd_eq $'executed T.C\nlocal T.A\nlocal T.B\nlocal T.W' remote_results S-8
  test_cmd_eq $'T.A\nT.B\nT.W\nT.C' run_targets S-8
  test_cmd_eq inline source_forms S-8 T.B "$tree"
)
