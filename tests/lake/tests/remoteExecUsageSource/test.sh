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

# Report the source form of each run of the target, including requests the fake refused. An inline source carries
# its local path as `path`, and `executable: true` exactly when the file has an executable bit.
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
    files = [item for item in row['params']['files'] if item['rel'] == src]
    if len(files) == 1 and src not in rels:
        assert files[0]['contents'].encode('utf-8') == (Path(tree) / source).read_bytes(), (target, 'inline bytes')
        assert os.path.samefile(files[0]['path'], Path(tree) / source), (target, files[0].get('path'))
        executable = os.stat(Path(tree) / source).st_mode & 0o111 != 0
        assert files[0].get('executable', False) is executable, (target, 'executable', files[0].get('executable'))
        print('inline')
    elif not files and rels[:1] == [src] and rels.count(src) == 1 and inputs[0].get('path'):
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
    if 'src/' + source not in act['argv']:
        continue
    found = [item for item in act['inputs'] if item[0] == 'src/' + source]
    assert [item[1] for item in found] == [f'{hashlib.sha256(data).hexdigest()}/{len(data)}'], (target, found)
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

# S-4: an executable B and a plain A each go inline, B with `executable: true`, and each has the action of its
# request by path from a copy of the tree to a client without inlineSourcePath. B's input keeps its executable bit
# either way. By path, neither gets a key or a trace, -o names neither, and an unused edit of A recompiles B.
(
  echo 'S-4: executable and plain sources go inline with the actions of their requests by path'
  export LAKE_CACHE_DIR="$W/S-4.cache" FAKE_CAS="$W/S-4.cas"
  tree="$W/S-4"
  make_chain "$tree"
  chmod +x "$tree/T/B.lean"
  remote_build S-4 "$tree" T.A T.B
  for mod in T.A T.B; do test_cmd_eq inline source_forms S-4 "$mod" "$tree"; done
  test_cmd_eq false source_executable S-4 T.A "$tree"
  test_cmd_eq true source_executable S-4 T.B "$tree"
  for mod in A B; do test_cmd usepack_has "$tree/$OUT/$mod.usepack" k; done
  (
    tree="$W/S-4-by-path"
    export FAKE_INLINE_SOURCE_PATH=0 LAKE_CACHE_DIR="$tree.cache" FAKE_CAS="$tree.cas"
    make_chain "$tree"
    chmod +x "$tree/T/B.lean"
    remote_build S-4-by-path "$tree" T.A T.B -o "$W/S-4-by-path.outputs.jsonl"
    for mod in T.A T.B; do test_cmd_eq path source_forms S-4-by-path "$mod" "$tree"; done
    test_cmd_eq true source_executable S-4-by-path T.B "$tree"
    check_lines S-4-by-path --modules T.A,T.B --expect 'T.A|T.B:result=executed,action=digest' \
      --same-as "$W/S-4.jsonl:action"
    for mod in A B; do
      assert_no_source_key "$tree/$OUT/$mod"
      test_exp ! -e "$tree/$OUT/$mod.trace"
    done
    test_exp -s "$tree/$OUT/B.olean"
    "$PYTHON" - "$W/S-4-by-path.outputs.jsonl" <<'PY'
import json, sys
from pathlib import Path

path = Path(sys.argv[1])
lines = [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []
assert all(isinstance(line, str) for line in lines[:1]), lines
assert lines[1:] == [], ('no by-path module may be exported', lines[1:])
PY
    recompile_after_edit S-4-by-path-edit "$tree"
  )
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

# S-10: Lake reads a source as UTF-8 text before it builds the module, so a source that is not UTF-8 fails
# before any request: it reaches the service neither inline nor by path, and gets no key and no trace.
(
  echo 'S-10: a source that is not UTF-8 is never sent'
  export LAKE_CACHE_DIR="$W/S-10.cache" FAKE_CAS="$W/S-10.cas"
  tree="$W/S-10"
  make_chain "$tree"
  printf -- '-- \377\n' >> "$tree/T/B.lean"
  status=0
  remote_build S-10 "$tree" T.B:elabArts || status=$?
  test_exp "$status" = 1
  match_text 'containing non UTF-8 data' "$W/S-10.out"
  match_text 'error: build failed' "$W/S-10.out"
  test_cmd_eq '' source_forms S-10 T.B "$tree"
  assert_no_source_key "$tree/$OUT/B"
  test_exp ! -e "$tree/$OUT/B.trace"
  test_exp ! -e "$tree/$OUT/B.olean"
)
