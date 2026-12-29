#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/lazy.sh
source ../remoteExecLazyReaderReplay/lib.sh

# The restore of a missing held file from its entry in the local Lake cache, by `lake build +T.B:olean`, when the entry
# cannot be taken: its bytes are not the record's, or it cannot be read. The build must then fetch the file as if no
# entry were there, with the job's own record and descriptors, and leave in the build directory neither the entry's
# bytes nor a link to it. Fixture (kept_fixture): the usage cutoff keeps T.B after an unused edit of T.A, with the Lake
# cache written; then T.B's `.olean` blob lost on the service and the file and its `.hash` deleted from the build
# directory, its entry kept in the cache. Rows:
#   r2-changed-entry: the entry's last byte changed, the blob back on the service. The build exits 0, warns that the
#     entry does not have the record's bytes, and fetches the file (a materialize, no run of T.B), which has the
#     record's bytes and is no link to the old entry. Then from copies of that state, `lake build T.C` gives the same
#     facts with the setting on and off (on_off_builds).
#   r2-control-no-entry: the same with the entry deleted: the same fetch with no warning, and no build after it.
#   unread-seq-1-RESTORE-BLOB: the entry mode 000 (not readable by the test's user), LAKE_RESTORE_ARTIFACTS=RESTORE
#     (false|true), the blob BLOB (present: back on the service; lost). (1) The build drops the link to the entry
#     after the failed read; with the blob present it fetches the file (a materialize, no run of T.B, the record's
#     bytes); with the blob lost it takes T.B's chain (a run of T.B with no action of the record's key, then exit 1
#     naming `lake build T.B`). Either way no unreadable file and no link to the entry stays. (2) The build again:
#     exit 0, and T.B's `.olean` is there and readable (with LAKE_RESTORE_ARTIFACTS=true it can be a link to the old
#     entry, readable by then). (3) The build again after `chmod 644` of the entry: exit 0. Then `lake env lean
#     T/C.lean` exits 0 with no run.
export LAKE_REMOTE_EXEC_LAZY=1

# The kept state, built once in $W/kept with its own store and Lake cache: the usage cutoff keeps T.B after an unused
# edit of T.A, with every artifact restored.
kept_seed() {
  export LAKE_USAGE_CUTOFF=1 LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true FAKE_CAS="$W/kept-cas"
  new_chain kept
  unused_edit "$W/kept"
  remote_build kept-seed "$W/kept" T.B
  sed_i 's/^def unused : Nat := 0$/def unused : Nat := 1/' "$W/kept/T/A.lean"
  remote_build kept-keep "$W/kept" T.B
  test_cmd_eq $'executed T.A\nkept T.B' remote_results kept-keep
}
( kept_seed )

# kept_fixture NAME: a copy of the kept state in $W/NAME, with its store and Lake cache; then T.B's `.olean` blob lost
# (a copy kept in $W/NAME-blob) and the file and its `.hash` deleted from the tree. Sets `tree`, `before` (a copy of
# T.B's trace), `b` (the blob's digest, the record's) and `entry` (T.B's `.olean` entry in the Lake cache). Leaves
# LAKE_RESTORE_ARTIFACTS=false.
kept_fixture() {
  local olean
  tree=$W/$1 before=$W/$1-before.trace
  # One `cp` keeps the tree's files hard links of their Lake cache entries, as the restore left them
  test_cmd mkdir -- "$W/$1.copy"
  test_cmd cp -a -- "$W/kept" "$W/kept-cache" "$W/kept-cas" "$W/$1.copy/"
  test_cmd mv -- "$W/$1.copy/kept" "$tree"
  test_cmd mv -- "$W/$1.copy/kept-cache" "$W/$1-cache"
  test_cmd mv -- "$W/$1.copy/kept-cas" "$W/$1-cas"
  export LAKE_USAGE_CUTOFF=1 LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true FAKE_CAS="$W/$1-cas" \
    LAKE_CACHE_DIR="$W/$1-cache"
  test_cmd cp "$tree/$OUT/B.trace" "$before"
  olean=$("$PYTHON" -c 'import json, sys; print(json.load(open(sys.argv[1]))["outputs"]["o"][0])' "$before")
  entry=$LAKE_CACHE_DIR/artifacts/$olean
  test_exp -f "$entry"
  test_exp -f "$tree/$OUT/B.olean"
  b=$(remote_digest "$tree" T.B olean)
  test_cmd cp -- "$(cas_blob "$b")" "$W/$1-blob"
  test_cmd rm -- "$(cas_blob "$b")" "$tree/$OUT/B.olean" "$tree/$OUT/B.olean.hash"
  test_exp ! -e "$tree/$OUT/B.olean"
  export LAKE_RESTORE_ARTIFACTS=false
}

# blob_back NAME: the service holds T.B's `.olean` blob again (kept_fixture's copy)
blob_back() { test_cmd cp -- "$W/$1-blob" "$(cas_blob "$b")"; }

# c_runs LABEL: for each action of build LABEL whose argv names T/C.lean, the first 16 hex digits of its key and the
# digest of its input T/B.olean
c_runs() {
  "$PYTHON" - "$W/$1.requests.actions" <<'PY'
import hashlib, json, sys
from pathlib import Path
p = Path(sys.argv[1])
for line in p.read_text().splitlines() if p.exists() else []:
    act = json.loads(line)
    if any('T/C.lean' in str(x) for x in act.get('argv', [])):
        found = [d for rel, d, _ in act['inputs'] if rel.endswith('T/B.olean')]
        print(f"{hashlib.sha256(line.encode()).hexdigest()[:16]}:{','.join(found) or 'none'}")
PY
}

# on_off_builds NAME TARGETS...: copies of $tree, its Lake cache and its store as $W/NAME-on and $W/NAME-off (and
# -cache, -cas); in each, `lake build` of each of TARGETS in turn with the service up, LAKE_REMOTE_EXEC_FALLBACK=fail
# and the setting on or off. The facts that the setting does not change: after each build the digest of T.B's `.olean`
# in the build directory and T.C's runs with the digest of their T.B `.olean`; at the end T.C's input hash. The two
# settings' facts must be equal.
on_off_builds() {
  local name=$1 s lazy i t
  shift
  for s in on off; do
    test_cmd cp -a -- "$tree" "$W/$name-$s"
    test_cmd cp -a -- "$LAKE_CACHE_DIR" "$W/$name-$s-cache"
    test_cmd cp -a -- "$FAKE_CAS" "$W/$name-$s-cas"
  done
  for s in on off; do
    if [ "$s" = on ]; then lazy=1; else lazy=0; fi
    i=0
    : > "$W/$name-$s.facts"
    for t in "$@"; do
      i=$((i + 1))
      LAKE_CACHE_DIR="$W/$name-$s-cache" FAKE_CAS="$W/$name-$s-cas" LAKE_REMOTE_EXEC_LAZY=$lazy \
        LAKE_REMOTE_EXEC_FALLBACK=fail run_status "$name-$s-$i" remote_build "$name-$s-$i" "$W/$name-$s" "$t"
      {
        echo "build $i ($t): exit $(status_of "$name-$s-$i")"
        echo "build $i: T.B .olean $(file_digest "$W/$name-$s/$OUT/B.olean")"
        echo "build $i: T.C runs: $(c_runs "$name-$s-$i" | tr '\n' ' ')"
      } >> "$W/$name-$s.facts"
    done
    if [ -f "$W/$name-$s/$OUT/C.trace" ]; then
      echo "T.C depHash: $(dep_hash "$W/$name-$s/$OUT/C.trace")" >> "$W/$name-$s.facts"
    else
      echo "T.C depHash: no trace" >> "$W/$name-$s.facts"
    fi
  done
  test_cmd diff -u "$W/$name-on.facts" "$W/$name-off.facts"
}

entry_fetch() (
  local name=$1 how=$2 tree before b entry old
  kept_fixture "$name"
  if [ "$how" = changed ]; then
    flip_last "$entry"
    # The old entry's inode: the save of the fetched file may put a new entry at the same path
    old=$W/$name.old-entry
    test_cmd ln -- "$entry" "$old"
  else
    test_cmd rm -- "$entry"
  fi
  blob_back "$name"
  run_status "$name-step" remote_build "$name-step" "$tree" +T.B:olean
  echo "INFO: $name-step: exit $(status_of "$name-step"); runs: $(module_runs "$name-step" | tr '\n' ' ')|" \
    "materialized: $(materialized "$name-step" | tr '\n' ' '); T.B .olean: $(file_digest "$tree/$OUT/B.olean");" \
    "record: $b"
  test_exp "$(status_of "$name-step")" = 0
  test_cmd_eq '' module_runs "$name-step" T.B
  match_text lib/lean/T/B.olean <(materialized "$name-step")
  test_cmd_eq "$b" file_digest "$tree/$OUT/B.olean"
  if [ "$how" = changed ]; then
    test_exp ! "$tree/$OUT/B.olean" -ef "$old"
    match_text 'the Lake cache entry does not have the bytes' "$W/$name-step.out"
    on_off_builds "$name" T.C
  else
    no_match_text 'the Lake cache entry does not have the bytes' "$W/$name-step.out"
  fi
)
row r2-changed-entry entry_fetch r2-changed-entry changed
row r2-control-no-entry entry_fetch r2-control-no-entry deleted

# record_key_of TRACE: the action key of the service record in a saved trace
record_key_of() { "$PYTHON" -c 'import json, sys; print(json.load(open(sys.argv[1]))["remote"]["action"].split("/")[0])' "$1"; }

# b_action_keys LABEL: the key of each action in build LABEL's action log whose argv names T/B.lean
b_action_keys() {
  "$PYTHON" - "$W/$1.requests.actions" <<'PY'
import hashlib, json, sys
from pathlib import Path
p = Path(sys.argv[1])
for line in p.read_text().splitlines() if p.exists() else []:
    if any('T/B.lean' in str(x) for x in json.loads(line).get('argv', [])):
        print(hashlib.sha256(line.encode()).hexdigest())
PY
}

# step_build LABEL: `lake build +T.B:olean` in $tree, then what it left for T.B's `.olean` in the build directory and
# the mode of the old entry, and the check that holds after every step: a file there is readable
step_build() {
  local f=$tree/$OUT/B.olean kind=missing digest=-
  run_status "$1" remote_build "$1" "$tree" +T.B:olean
  if [ -L "$f" ]; then kind=symlink; elif [ -f "$f" ]; then kind=regular; fi
  if [ -r "$f" ]; then digest=$(file_digest "$f"); elif [ -e "$f" ]; then digest=unreadable; fi
  echo "INFO: $1: B.olean $kind, mode $(stat -c %A -- "$f" 2> /dev/null || echo -), digest $digest, .hash" \
    "$(cat "$f.hash" 2> /dev/null || echo -), the old entry $([ "$f" -ef "$old" ] && echo yes || echo no); old entry" \
    "mode $(stat -c %A -- "$old"); runs: $(module_runs "$1" | tr '\n' ' ')| materialized: $(materialized "$1" | tr '\n' ' ')"
  no_match_pat 'PANIC|uncaught exception' "$W/$1.out"
  if [ -e "$f" ]; then test_exp -r "$f"; fi
}

unread_seq() (
  local restore=$1 blob=$2 name=unread-seq-1-$1-$2 tree before b entry old rk k
  kept_fixture "$name"
  export LAKE_RESTORE_ARTIFACTS=$restore
  test_cmd chmod 000 -- "$entry"
  if [ -r "$entry" ]; then echo "FAILURE (environment): the test's user can read a mode-000 file"; exit 1; fi
  # The entry's inode: a later save of a fetched file may put a new entry at the same path
  old=$W/$name.old-entry
  test_cmd ln -- "$entry" "$old"
  if [ "$blob" = present ]; then blob_back "$name"; fi
  step_build "$name-1"
  test_exp ! "$tree/$OUT/B.olean" -ef "$old"
  if [ "$blob" = present ]; then
    test_exp "$(status_of "$name-1")" = 0
    test_cmd_eq '' module_runs "$name-1" T.B
    match_text lib/lean/T/B.olean <(materialized "$name-1")
    test_cmd_eq "$b" file_digest "$tree/$OUT/B.olean"
  else
    test_exp "$(status_of "$name-1")" != 0
    match_pat '^T\.B!?$' <(module_runs "$name-1")
    rk=$(record_key_of "$before")
    for k in $(b_action_keys "$name-1"); do test_exp "$k" != "$rk"; done
    match_text 'lake build T.B`' "$W/$name-1.out"
  fi
  step_build "$name-2"
  test_exp "$(status_of "$name-2")" = 0
  test_exp -f "$tree/$OUT/B.olean"
  if [ "$blob" = present ]; then test_cmd_eq '' module_runs "$name-2" T.B; fi
  test_cmd chmod 644 -- "$entry"
  run_status "$name-3" remote_build "$name-3" "$tree" +T.B:olean
  test_exp "$(status_of "$name-3")" = 0
  service_at "$name-env" "$tree" env lean T/C.lean
  test_cmd_eq '' requests "$name-env" run
)
for restore in false true; do
  for blob in present lost; do
    row "unread-seq-1-$restore-$blob" unread_seq "$restore" "$blob"
  done
done

finish_rows
