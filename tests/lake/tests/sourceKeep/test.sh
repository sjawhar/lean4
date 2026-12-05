#!/usr/bin/env bash
# LINUX-2676: state transitions of the source keep and its cache entries.
source ./compare.sh

check_answer() {
  check "$LAKE" env lean Check.lean > "$CASE/answer"
  check test "$(cat "$CASE/answer")" = "$1"
}

save_identity() {
  cp "$LIB/B.trace" "$CASE/$1.trace"
  read_record "$LIB/B" k usekey > "$CASE/$1.usekey"
}

check_identity() {
  check "$PYTHON" - "$CASE" "$LIB/B.trace" <<'PY'
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
old = json.loads((root / 'old.trace').read_text())
new = json.loads(Path(sys.argv[2]).read_text())
fresh = json.loads((root / 'clean.trace').read_text())
key = json.loads((root / 'new.usekey').read_text())
old_key = json.loads((root / 'old.usekey').read_text())
for trace_field, key_field in [('depHash', 'input'), ('localHash', 'local')]:
    assert old[trace_field] == old_key[key_field]
    assert old[trace_field] != new[trace_field], (trace_field, 'did not change')
    assert new[trace_field] == key[key_field] == fresh[trace_field], (trace_field, new, key, fresh)
PY
}

k1_or_k2() {
  keep_fixture
  seed T.A
  if [[ $ROW == K-2 ]]; then
    replace_once T/B.lean '-- red' '-- tan'
    build_edit T.A
    test "$BUILD_RC" = 0
    if [[ $BASELINE != 1 ]]; then check_keep; fi
    check_no_build A
    compare_fresh T.A
    save_identity old
    replace_once T/B.lean '-- tan' '-- sky'
  else
    save_identity old
    replace_once T/B.lean '-- red' '-- tan'
  fi
  build_edit T.A
  check test "$BUILD_RC" = 0
  check_keep
  check_no_build A
  check match_text 'B-log: seven' "$CASE/edit.log"
  check_answer 7
  if [[ $BUILD_RC == 0 ]]; then save_identity new; fi
  compare_fresh T.A
  check_identity
}

trivia_edit() {
  local old=$1 new=$2
  keep_fixture
  if [[ $ROW != K-4 ]]; then replace_once T/B.lean '-- red' "$old"; fi
  if [[ $ROW == K-4 ]]; then
    # In front of the first token, not merely another command's trailing trivia.
    { printf '%s\n' "$old"; cat T/B.lean; } > T/B.tmp
    mv T/B.tmp T/B.lean
  elif [[ $ROW == K-5 ]]; then
    printf '#exit\ndef ignored := 123\n' >> T/B.lean
    old='ignored := 123'
    new='ignored := 456'
  elif [[ $ROW == K-16 ]]; then
    "$PYTHON" -c 'from pathlib import Path; p = Path("T/B.lean"); p.write_bytes(p.read_bytes().replace(b"\n", b"\r\n"))'
  fi
  seed T.A
  replace_once T/B.lean "$old" "$new"
  build_edit T.A
  check_keep
  check_no_build A
  check_answer 7
  compare_fresh T.A
}

length_edit() {
  local old=$1 new=$2
  keep_fixture
  if [[ $ROW == K-7-spaces ]]; then
    replace_once T/B.lean 'def first := 3' "$old"
  else
    replace_once T/B.lean '-- red' "$old"
  fi
  seed T.A
  replace_once T/B.lean "$old" "$new"
  build_edit T.A
  check_action Built
  check_verdict length
  check_action Replayed A
  check_no_build A
  check_answer 7
  compare_fresh T.A
}

k8() {
  keep_fixture
  replace_once T/B.lean '-- red' '/-- Old. -/'
  seed T.A
  replace_once T/B.lean '/-- Old. -/' '/-- New. -/'
  build_edit T.A
  check_action Built
  check_verdict 'changed retained bytes'
  check_no_build A
  check_answer 7
  compare_fresh T.A
}

k9() {
  keep_fixture
  replace_once T/B.lean 'def answer := first + 4' 'def answer : Int := 0 -- 2'
  seed T.A
  replace_once T/B.lean '0 -- 2' '0 -  2'
  build_edit T.A
  check_action Built
  check_action Built A
  check_verdict 'relex at [0-9]+|changed retained bytes'
  check_answer -2
  compare_fresh T.A
}

imports_edit() {
  local used=$1
  keep_fixture
  printf '%s\n' '/-! LINUX-2676: A used and an unused input. -/' 'def fromC := 3' 'def spare := 0' > T/C.lean
  { echo 'import T.C'; cat T/B.lean; } > T/B.tmp
  mv T/B.tmp T/B.lean
  replace_once T/B.lean 'def first := 3' 'def first := fromC'
  seed T.A
  cp "$LIB/C.olean" "$CASE/old-C.olean"
  replace_once T/B.lean '-- red' '-- tan'
  if [[ $used == yes ]]; then
    replace_once T/C.lean 'fromC := 3' 'fromC := 4'
  else
    # Change the syntax and ranges of an unused declaration, but not its
    # digest. This isolates same-path output equality from changed usage records.
    replace_once T/C.lean 'spare := 0' 'spare := (0)'
  fi
  build_edit T.A
  check_action Built C
  if cmp -s "$CASE/old-C.olean" "$LIB/C.olean"; then check false; fi
  if [[ $used == yes ]]; then
    check_action Built
    check_verdict 'recheck|imports changed|used digest changed'
    check_action Built A
    check_answer 8
  else
    check_keep
    check_no_build A
    check_answer 7
  fi
  compare_fresh T.A
}

k12() {
  if [[ ! -f $REMOTE_DIR/usage-cutoff.sh ]]; then service_skip; fi
  keep_fixture
  configure_remote
  mkdir "$CASE/probe"
  cp -r T lakefile.toml "$CASE/probe/"
  lake_out -d "$CASE/probe" build -v T.B
  if ! grep -q 'lake: usage cutoff:' produced.out; then service_skip; fi
  unset LAKE_REMOTE_EXEC
  seed T.A
  replace_once T/B.lean '-- red' '-- tan'
  export LAKE_USAGE_CUTOFF_KEEP=false
  build_edit T.A
  check_action Built
  check no_match_text 'source keep: decision T.B' "$CASE/edit.log"
  check test "$BUILD_RC" = 0
  compare_fresh T.A
}

k13() {
  keep_fixture
  export LAKE_USAGE_CUTOFF=0
  seed T.A
  replace_once T/B.lean '-- red' '-- tan'
  build_edit T.A
  check_action Built
  check no_match_text 'source keep: decision T.B' "$CASE/edit.log"
  for ext in usage usekey resolved usepack; do check test ! -e "$LIB/B.$ext"; done
  check_answer 7
  compare_fresh T.A
}

k14() {
  keep_fixture
  seed T.A
  read_record "$LIB/B" u usage > "$CASE/current.usage"
  read_record "$LIB/B" k usekey > "$CASE/current.usekey"
  # Downgrade the saved payload and bind the key to those bytes. Leaving the old
  # digest would test only a broken key/record binding, not a version-14 record.
  "$PYTHON" - "$CASE" <<'PY'
import hashlib
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
usage = json.loads((root / 'current.usage').read_text())
usage['version'] = 14
usage.pop('source', None)
legacy = json.dumps(usage, separators=(',', ':')).encode()
(root / 'old.usage').write_bytes(legacy)
key = json.loads((root / 'current.usekey').read_text())
key['usage'] = hashlib.sha256(legacy).hexdigest()[:32]
(root / 'old.usekey').write_text(json.dumps(key, separators=(',', ':')))
PY
  usepack_set "$LIB/B.usepack" u "$CASE/old.usage"
  usepack_set "$LIB/B.usepack" k "$CASE/old.usekey"
  replace_once T/B.lean '-- red' '-- tan'
  build_edit T.A
  check_action Built
  check_verdict no-record
  check_answer 7
  compare_fresh T.A
}

k15() {
  keep_fixture
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  seed T.A
  replace_once T/B.lean '-- red' '-- tan'
  build_edit T.A
  check_keep
  check_no_build A
  local input local_hash
  input=$(json_field depHash < "$LIB/B.trace")
  local_hash=$(json_field localHash < "$LIB/B.trace")
  check test -s "$LAKE_CACHE_DIR/outputs/test/$input.json"
  check compgen -G "$LAKE_CACHE_DIR/usage-index/test/$local_hash/*.json"
  compare_fresh T.A
  mkdir "$CASE/restored"
  cp -r T lakefile.toml Check.lean "$CASE/restored/"
  cd "$CASE/restored"
  build_edit T.A
  check test "$BUILD_RC" = 0
  for mod in A B; do
    check grep -Fx -- "trace: restored artifact from cache to: $PWD/$LIB/$mod.olean" "$CASE/edit.log"
    check_no_build "$mod"
    check test -s "$LIB/$mod.olean"
  done
  check_answer 7
  compare_fresh T.A
}

k17() {
  keep_fixture
  # Keep coordination out of Lean's usage records: each compile calls the same IO routine.
  cat > race-gate.sh <<'BASH'
[[ -e race.arm ]] || exit 0
: > race.ready
for ((i=0; i<300; i++)); do
  [[ ! -e race.go ]] || exit 0
  sleep 0.1
done
echo 'timed out waiting for source edit' >&2
exit 1
BASH
  cat > T/C.lean <<'LEAN'
/-! LINUX-2676: Hold an import build after Lake has read its dependent's header. -/
def spare := 0
#eval show IO Unit from do
  discard <| IO.Process.run { cmd := "bash", args := #["race-gate.sh"] }
LEAN
  { echo 'import T.C'; cat T/B.lean; } > T/B.tmp
  mv T/B.tmp T/B.lean
  seed T.A
  replace_once T/B.lean '-- red' '-- tan'
  replace_once T/C.lean 'spare := 0' 'spare := 1'
  touch race.arm
  "$LAKE" build -v T.A > "$CASE/race.log" 2>&1 &
  local pid=$! status=0
  for _ in $(seq 1 300); do
    [[ -f race.ready ]] && break
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  if [[ ! -f race.ready ]]; then
    kill "$pid" 2>/dev/null || true
    wait "$pid" || true
    cat "$CASE/race.log"
    false
  fi
  replace_once T/B.lean 'def answer := first + 4' 'def answer := first + 5'
  touch race.go
  wait "$pid" || status=$?
  cat "$CASE/race.log"
  check test "$status" = 1
  check match_text 'T/B.lean: source file was modified during the build' "$CASE/race.log"
  check test ! -e "$LIB/B.usekey"
  if usepack_has "$LIB/B.usepack" k; then check false; fi
  build_edit T.A
  check_action Built
  check_answer 8
  compare_fresh T.A
  rm race.arm
}

k18() {
  keep_fixture
  seed T.A
  replace_once T/B.lean '-- red' '-- tan'
  build_edit T.A
  check_keep
  compare_fresh T.A
  replace_once T/B.lean '-- tan' $'-- tan\n-- extra'
  build_edit T.A
  check_action Built
  check_verdict length
  check_answer 7
  compare_fresh T.A
}

removed_comment() {
  keep_fixture
  seed T.A
  # The leading newline and the lexer endpoint do not move, but this run
  # no longer contains a comment and must disappear from the usage record.
  replace_once T/B.lean '-- red' '      '
  build_edit T.A
  check test "$BUILD_RC" = 0
  check_action Built
  check_verdict 'relex at [0-9]+'
  check_no_build A
  check_answer 7
  compare_fresh T.A
}

run_row K-1 k1_or_k2
run_row K-2 k1_or_k2
run_row K-3 trivia_edit '/- a /- red -/ b -/' '/- a /- tan -/ b -/'
run_row K-4 trivia_edit '/- old copyright -/' '/- new copyright -/'
run_row K-5 trivia_edit '-- red' '-- red'
run_row K-6 length_edit '-- red' $'-- red\n-- extra'
run_row K-7-spaces length_edit 'def first := 3   ' 'def first := 3'
run_row K-7-blank length_edit '-- red' $'-- red\n'
run_row K-8 k8
run_row K-9 k9
run_row K-10 imports_edit no
run_row K-11 imports_edit yes
run_row K-12 k12
run_row K-13 k13
run_row K-14 k14
run_row K-15 k15
run_row K-16 trivia_edit '-- red' '-- tan'
run_row K-17 k17
run_row K-18 k18
run_row removed-comment removed_comment
finish_rows
