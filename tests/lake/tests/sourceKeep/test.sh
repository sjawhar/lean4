#!/usr/bin/env bash
# State transitions of the source keep and its cache entries.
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

imports_edit_followup() {
  replace_once T/B.lean '-- tan' $'-- tan\n-- pad'
}

imports_edit() {
  local edit=$1
  keep_fixture
  printf '%s\n' '/-! A used and an unused input. -/' 'def fromC := 3' 'def spare := 0' > T/C.lean
  { echo 'import T.C'; cat T/B.lean; } > T/B.tmp
  mv T/B.tmp T/B.lean
  replace_once T/B.lean 'def first := 3' 'def first := fromC'
  seed T.A
  cp "$LIB/C.olean" "$CASE/old-C.olean"
  replace_once T/B.lean '-- red' '-- tan'
  case $edit in
    used) replace_once T/C.lean 'fromC := 3' 'fromC := 4' ;;
    added) printf '%s\n' 'def unusedByB := 0' >> T/C.lean ;;
    same)
      # The syntax and ranges change, but all of the digests stay the same.
      replace_once T/C.lean 'spare := 0' 'spare := (0)' ;;
  esac
  build_edit T.A
  check_action Built C
  if cmp -s "$CASE/old-C.olean" "$LIB/C.olean"; then check false; fi
  case $edit in
    used)
      check_action Built
      check_verdict 'recheck|imports changed|used digest changed'
      check_action Built A
      check_answer 8
      compare_fresh T.A ;;
    added)
      check test "$BUILD_RC" = 0
      check_action Built
      check_verdict "imports changed: an import's provides digest changed"
      check_no_build A
      check_answer 7
      # A can still replay via the ordinary import cutoff, retaining its old import digests.
      compare_fresh --repeat-import-cutoff imports_edit_followup T.A ;;
    same)
      check_keep
      check_no_build A
      check_answer 7
      compare_fresh T.A ;;
  esac
}

k12() {
  keep_fixture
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

# member_format USAGE KEY: B's records rewritten to another `.usage` and `.usekey` format version, the key bound to the
# rewritten bytes. This Lake reads neither as its own, so a same-width comment edit compiles B.
member_format() {
  keep_fixture
  seed T.A
  read_record "$LIB/B" u usage > "$CASE/current.usage"
  read_record "$LIB/B" k usekey > "$CASE/current.usekey"
  "$PYTHON" - "$CASE" "$1" "$2" <<'PY'
import hashlib
import json
from pathlib import Path
import sys

root, usage_version, key_version = Path(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3])
usage = json.loads((root / 'current.usage').read_text())
usage['version'] = usage_version
other = json.dumps(usage, separators=(',', ':')).encode()
(root / 'other.usage').write_bytes(other)
key = json.loads((root / 'current.usekey').read_text())
key['version'] = key_version
key['usage'] = hashlib.sha256(other).hexdigest()[:32]
(root / 'other.usekey').write_text(json.dumps(key, separators=(',', ':')))
PY
  usepack_set "$LIB/B.usepack" u "$CASE/other.usage"
  usepack_set "$LIB/B.usepack" k "$CASE/other.usekey"
  replace_once T/B.lean '-- red' '-- tan'
  build_edit T.A
  check test "$BUILD_RC" = 0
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
  local input local_hash mod restored usage_entry=
  input=$(json_field depHash < "$LIB/B.trace")
  local_hash=$(json_field localHash < "$LIB/B.trace")
  check test -s "$LAKE_CACHE_DIR/outputs/test/$input.json"
  for usage_entry in "$LAKE_CACHE_DIR/usage-index/test/$local_hash"/*.json; do
    if [[ -f "$usage_entry" ]]; then break; fi
  done
  check test -f "$usage_entry"
  compare_fresh T.A
  mkdir "$CASE/restored"
  cp -r T lakefile.toml Check.lean "$CASE/restored/"
  cd "$CASE/restored"
  build_edit T.A
  check test "$BUILD_RC" = 0
  for mod in A B; do
    restored="$PWD/$LIB/$mod.olean"
    if [[ $OS == Windows_NT ]]; then restored=$(cygpath -w "$restored"); fi
    check grep -Fx -- "trace: restored artifact from cache to: $restored" "$CASE/edit.log"
    check_no_build "$mod"
    check test -s "$LIB/$mod.olean"
  done
  check_answer 7
  compare_fresh T.A
}

# The log names a restore of B through the usage index: an entry in the index directory of B's local hash.
check_index_restore() {
  local local_hash entry names=
  local_hash=$(json_field localHash < "$CASE/pkg/$LIB/B.trace")
  for entry in "$LAKE_CACHE_DIR/usage-index/test/$local_hash"/*.json; do
    if [[ -f $entry ]]; then
      entry=${entry##*/}
      names+="${names:+|}${entry%.json}"
    fi
  done
  check test -n "$names"
  check match_pat "usage index: restored (${names}) \\(" "$CASE/edit.log"
}

# restore_here DIR KIND [fetched]: copies the current tree's sources into DIR, with no build directory, builds T.A
# there, and checks that B was restored from the cache as KIND says, with the seed's bytes. `fetched` skips the seed
# tree's fetch of held outputs, which an earlier call did.
restore_here() {
  local dir=$1 kind=$2 seed=${3:-fetch}
  mkdir -p "$dir"
  cp -r T lakefile.toml Check.lean "$dir/"
  cd "$dir"
  test ! -e "$LIB"
  build_edit T.A
  check test "$BUILD_RC" = 0
  check_no_build A
  check_no_build B
  case $kind in
    files) check grep -Fx -- "trace: restored artifact from cache to: $(pwd -P)/$LIB/B.olean" "$CASE/edit.log" ;;
    index) check_index_restore ;;
    *)
      if [[ $SERVICE == 1 ]]; then
        # B's mapping resolves per file from its service record, which still names the removed `.olean`; a packed
        # archive is refused (`needRecord` in `Module.fetchRemote`), so the usage index restores B.
        check_action Replayed
        if [[ $kind == packed-archive ]]; then check_index_restore; fi
      else
        check_action Unpacked
      fi
      ;;
  esac
  # With lazy service outputs, either tree can still hold B's files, whose bytes `cmp` reads.
  check fetch_held
  if [[ $seed == fetch ]]; then check fetch_held_in "$CASE/pkg"; fi
  check cmp "$CASE/pkg/$LIB/B.olean" "$LIB/B.olean"
  check cmp "$CASE/pkg/$LIB/B.usepack" "$LIB/B.usepack"
}

# check_source_entries FIRST SECOND: B's traces in the restored trees FIRST and SECOND have the same `source` entry, a
# string that holds no path, and neither trace holds the absolute path of its own tree.
check_source_entries() {
  check "$PYTHON" - "$LIB/B.trace" "$(cd -- "$1" && pwd -P)" "$(cd -- "$2" && pwd -P)" <<'PY'
import json
from pathlib import Path
import sys

entries = []
for tree in sys.argv[2:]:
    data = (Path(tree) / sys.argv[1]).read_bytes()
    assert tree.encode() not in data, (tree, data)
    entries.append(json.loads(data)['source'])
assert entries[0] == entries[1], entries
assert isinstance(entries[0], str) and '/' not in entries[0] and '\\' not in entries[0], entries[0]
PY
}

keep_after_restore() {
  local kind=$1 source_record=${2:-present} ir=.lake/build/ir/T
  keep_fixture
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  unset LAKE_REMOTE_CACHE
  local archive=
  case $kind in
    mapped-archive)
      seed T.A -o "$CASE/outputs.jsonl"
      archive="$(cat "$ir/B.ltar.hash").ltar"
      ;;
    packed-archive)
      seed T.A
      # The archive packs B's files, which the build service can still hold after the seed.
      fetch_held
      # Include the usage pack in the archive itself, as `lake cache push` does.
      local sysroot
      sysroot=$(norm_path "$("$LAKE" env printenv LEAN_SYSROOT)")
      local -a files=(-i 0 B.olean -i 0 B.ilean -i 1 B.c -i 0 B.usepack)
      if [[ -f "$ir/B.bc" ]]; then files+=(-i 1 B.bc); fi
      "$sysroot/bin/leantar" -s -C "$LIB" -C "$ir" "$CASE/B.ltar" B.trace "${files[@]}"
      archive="$("$LAKE" env lean --run "$SOURCE_KEEP_DIR/../remoteCachePush/HashFile.lean" "$CASE/B.ltar").ltar"
      mv -- "$CASE/B.ltar" "$LAKE_CACHE_DIR/artifacts/$archive"
      ;;
    files|index) seed T.A ;;
  esac
  if [[ -n $archive ]]; then
    # Make B use the archive, not the individual files.
    local input
    input=$(json_field depHash < "$LIB/B.trace")
    "$PYTHON" - "$LAKE_CACHE_DIR/outputs/test/$input.json" "$archive" "$kind" <<'PY'
import json
from pathlib import Path
import sys

mapping = Path(sys.argv[1])
entry = json.loads(mapping.read_text())
archive = sys.argv[2]
if sys.argv[3] == 'mapped-archive':
    entry['data']['l'] = archive
else:
    entry['data'] = archive
mapping.write_text(json.dumps(entry))
PY
    rm -- "$LAKE_CACHE_DIR/artifacts/$(cat "$LIB/B.olean.hash").olean"
  elif [[ $kind == index ]]; then
    # Without B's mapping, the lookup by input hash misses, and only the usage index restores B.
    local input
    input=$(json_field depHash < "$LIB/B.trace")
    rm -- "$LAKE_CACHE_DIR/outputs/test/$input.json"
  fi
  restore_here "$CASE/restored" "$kind"
  case $source_record in
    missing|with-path)
      "$PYTHON" - "$LIB/B.trace" "$source_record" "$(pwd -P)/T/B.lean" <<'PY'
import json
from pathlib import Path
import sys

p, record, source_file = Path(sys.argv[1]), sys.argv[2], sys.argv[3]
trace = json.loads(p.read_text())
assert trace['localHash'] and not trace['inputs']
if record == 'missing':
    del trace['source']
else:
    # A `[path, hash]` entry: the source's absolute path in this tree beside its hash
    assert isinstance(trace['source'], str), trace['source']
    trace['source'] = [source_file, trace['source']]
p.write_text(json.dumps(trace))
PY
      ;;
    elsewhere)
      # A restore of B in a tree at another absolute path writes the same entry, which keeps B there too.
      local first=$PWD
      restore_here "$CASE/moved/again/tree" "$kind" fetched
      check_source_entries "$first" "$PWD"
      ;;
  esac

  # This cache was populated only for the original text.
  replace_once T/B.lean '-- red' '-- tan'
  build_edit T.A
  check test "$BUILD_RC" = 0
  case $source_record in
    missing|with-path)
      check_action Built
      check test "$(grep -Eo 'source keep: decision T\.B .*' "$CASE/edit.log" || true)" \
        = 'source keep: decision T.B no-record'
      ;;
    *) check_keep ;;
  esac
  check_no_build A
  check_answer 7
  compare_fresh T.A
}

# B's own archive in the build directory replaces its missing `.olean` (`unpackLocalLtar`). The trace that leantar
# unpacks keeps no local hash or source, so the unpack records them for the next source keep.
keep_after_local_ltar_unpack() {
  local_row "B's service record, not its own archive, restores its missing .olean"
  local ir=.lake/build/ir/T
  keep_fixture
  # `-o` packs B's outputs into its own archive.
  seed T.A -o "$CASE/outputs.jsonl"
  test -s "$ir/B.ltar"
  test -s "$ir/B.ltar.hash"
  cp -- "$LIB/B.olean" "$CASE/B.olean"
  rm -- "$LIB/B.olean" "$LIB/B.olean.hash"
  build_edit T.A
  check test "$BUILD_RC" = 0
  check_action Replayed
  check_no_build B
  # The row reads no artifact cache (`LAKE_ARTIFACT_CACHE=false`): nothing restores B from it.
  check no_match_pat 'Unpacked T\.B([ :()]|$)|restored artifact from cache' "$CASE/edit.log"
  check cmp "$CASE/B.olean" "$LIB/B.olean"

  replace_once T/B.lean '-- red' '-- tan'
  build_edit T.A
  check test "$BUILD_RC" = 0
  check_keep
  check_no_build A
  check_answer 7
  compare_fresh T.A
}

k17() {
  keep_fixture
  # Keep coordination out of Lean's usage records: each compile calls the same IO routine.
  # A service compile runs in another directory with no `PATH`: name the gate, its files and its programs by absolute
  # path. Lean on Windows (no service mode) takes no MSYS path, so there it finds `bash` on its `PATH`.
  local bash=bash
  if [[ $OS != Windows_NT ]]; then bash=$(command -v bash); fi
  {
    printf 'dir=%q sleep=%q\n' "$PWD" "$(command -v sleep)"
    cat <<'BASH'
[[ -e $dir/race.arm ]] || exit 0
: > "$dir/race.ready"
for ((i=0; i<300; i++)); do
  [[ ! -e $dir/race.go ]] || exit 0
  "$sleep" 0.1
done
echo 'timed out waiting for source edit' >&2
exit 1
BASH
  } > race-gate.sh
  cat > T/C.lean <<LEAN
/-! Hold an import build after Lake has read its dependent's header. -/
def spare := 0
#eval show IO Unit from do
  discard <| IO.Process.run { cmd := "$bash", args := #["$PWD/race-gate.sh"] }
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
  check match_pat 'T[/\\]B\.lean: source file was modified during the build' "$CASE/race.log"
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

mismatched_mask() {
  keep_fixture
  wrap_lean
  # Change only Lean's recorded mask before Lake binds the actual .usage bytes to the key.
  cat > "$CASE/wrong-mask.py" <<'PY'
import json
from pathlib import Path
import sys

path = Path(sys.argv[1])
data = path.read_bytes()
mask = json.loads(data)['source']['mask'].encode()
assert len(mask) == 32
wrong = (b'1' if mask[:1] == b'0' else b'0') + mask[1:]
field = b'"mask":"' + mask + b'"'
assert data.count(field) == 1
path.write_bytes(data.replace(field, b'"mask":"' + wrong + b'"', 1))
PY
  with_hook "$CASE/wrong-mask.py" seed T.A
  read_record "$LIB/B" u usage > "$CASE/masked.usage"
  read_record "$LIB/B" k usekey > "$CASE/masked.usekey"
  check "$PYTHON" - "$CASE" <<'PY'
import hashlib
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
usage = (root / 'masked.usage').read_bytes()
key = json.loads((root / 'masked.usekey').read_bytes())
assert key['usage'] == hashlib.sha256(usage).hexdigest()[:32]
assert 'smask' not in key
PY
  replace_once T/B.lean '-- red' '-- tan'
  build_edit T.A
  check test "$BUILD_RC" = 0
  check_action Built
  check_verdict no-record
  check_no_build A
  check_answer 7
  compare_fresh T.A
}

# A `lean` whose githash is not Lake's: the keep relexes an edit with the lexer linked into Lake, which is that `lean`'s
# only for the same githash, so B compiles. The wrapper goes in before the seed, since Lake's traces name the githash.
other_lean_githash() {
  keep_fixture
  wrap_lean ffffffffffffffffffffffffffffffffffffffff
  seed T.A
  replace_once T/B.lean '-- red' '-- tan'
  build_edit T.A
  check test "$BUILD_RC" = 0
  check_action Built
  check no_match_pat 'source keep: decision' "$CASE/edit.log"
  check_answer 7
  compare_fresh T.A
}

changed_mtime() {
  keep_fixture
  if [[ $OS == Windows_NT ]]; then
    # Lean cannot run the shell wrapper as an executable on Windows.
    printf '%s\n' '#eval IO.FS.writeBinFile "T/B.lean" ⟨#[255]⟩' >> T/B.lean
    touch -t 200001010000 T/B.lean
    build_edit T.A
  else
    wrap_lean
    # The compiler succeeded; a subsequent rewrite with a known new mtime must discard its outputs.
    cat > "$CASE/bad-source.py" <<'PY'
import os
from pathlib import Path

# This hook is in the case directory, beside the package.
path = Path(__file__).parent / 'pkg' / 'T' / 'B.lean'
old = path.stat()
path.write_bytes(b'\xff')
os.utime(path, ns=(old.st_atime_ns, old.st_mtime_ns + 5_000_000_000))
PY
    with_hook "$CASE/bad-source.py" build_edit T.A
  fi
  check test "$BUILD_RC" = 1
  check match_pat 'T[/\\]B\.lean: source file was modified during the build; its outputs were discarded' "$CASE/edit.log"
  check test ! -e "$LIB/B.olean"
  check test ! -e "$LIB/B.usepack"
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
run_row K-10 imports_edit same
run_row K-11 imports_edit used
run_row K-12 k12
run_row K-13 k13
run_stamp_row K-14 k14
# Two older formats of the records: `.usage` 15 with `.usekey` 17, and `.usage` 14 with `.usekey` 16
run_stamp_row K-14-other-member-format member_format 15 17
run_stamp_row K-14-base-format member_format 14 16
run_row K-15 k15
run_stamp_row keep-after-cache-restore keep_after_restore files
run_stamp_row keep-after-cache-restore-no-source-record keep_after_restore files missing
run_stamp_row keep-after-cache-restore-path-source keep_after_restore files with-path
run_stamp_row keep-after-cache-restore-elsewhere keep_after_restore files elsewhere
run_stamp_row keep-after-mapped-archive-restore keep_after_restore mapped-archive
run_stamp_row keep-after-packed-archive-restore keep_after_restore packed-archive
run_stamp_row keep-after-index-restore keep_after_restore index
run_stamp_row keep-after-local-ltar-unpack keep_after_local_ltar_unpack
run_row K-16 trivia_edit '-- red' '-- tan'
run_row K-17 k17
run_row K-18 k18
run_row removed-comment removed_comment
run_row added-import-provides imports_edit added
run_stamp_row mismatched-mask mismatched_mask
run_stamp_row other-lean-githash other_lean_githash
run_row changed-mtime changed_mtime
finish_rows
