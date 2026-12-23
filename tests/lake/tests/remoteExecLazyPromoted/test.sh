#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/lazy.sh
source ../remoteExec/promotion.sh
export LAKE_REMOTE_EXEC_LAZY=1 LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true

# P-1: promotion replaces local bytes, but an ordinary remote build still holds outputs.
(
  export LAKE_USAGE_CUTOFF=1
  inventory=(T.A:leaf T.I:plain T.W:plain T.M:plain)
  tree="$W/remote"
  before="$W/before"
  # The outage's down file and the hold's release file (`promotion.sh`), where remoteExecUsagePromoted keeps them; the
  # subshell removes them when it exits, also after a failure
  outage=$(mktemp -d /tmp/lake-lazy-promoted.XXXXXX)
  trap 'rm -rf "$outage"' EXIT
  make_promotion "$tree"
  mkdir "$before"
  touch "$outage/down"
  promote_watcher "$outage" "$tree" "$before" "$W/promote.requests" "$before/open-A.olean" &
  FAKE_DOWN_FILE="$outage/down" LAKE_REMOTE_EXEC_FALLBACK=local \
    LAKE_TEST_HOLD_AFTER="lake-test-hold-promote=$outage/promote" remote_build promote "$tree" T.M:elabArts
  check_record_requests promote "$tree" on "${inventory[@]}"
  test_cmd_eq $'executed T.M\nlocal T.A\nlocal T.I\nlocal T.W' remote_results promote
  test_cmd_eq $'T.A\nT.I\nT.W\nT.M' module_runs promote
  test_cmd "$PYTHON" "$RECORD_CHECK" promotion-inputs "$W/promote.requests" "$tree" "$before"

  # I's old key bound a different input hash. Its final key binds the retraced hash.
  usepack_part "$before/I.usepack" k > "$before/I.key"
  test_exp "$(dep_hash "$before/I.trace")" = "$("$PYTHON" -c 'import json,sys; print(json.load(open(sys.argv[1]))["input"])' "$before/I.key")"
  test_exp "$(dep_hash "$before/I.trace")" != "$(dep_hash "$tree/$OUT/I.trace")"
  check_record_tree promote "$tree" "$LAKE_CACHE_DIR" promotion promote "${inventory[@]}"
  lazy_check promotion "$tree" "$W/promote.requests" "$W/promote.parts" T.A T.I T.W
  lazy_check cutoff "$tree" "$W/promote.parts" T.M:held
  test_cmd cmp "$before/open-A.olean" "$before/T.A.olean"

  make_promotion "$W/reference"
  LAKE_CACHE_DIR="$W/reference-cache" build_at reference "$W/reference" T.M:elabArts
  check_record_tree reference "$W/reference" "$W/reference-cache" index - "${inventory[@]}"
  compare_record_trees promote "$tree" reference "$W/reference" "${inventory[@]}"
)

# P-2 (remoteExec D13): one process promotes A while the other waits on A's input lock.
# The waiting process restores the promoted outputs instead of sending another run of A.
if [ "$UNAME" != Linux ] || [ ! -d "/proc/$$/fd" ]; then
  printf '%s\n' 'SKIPPED: the promotion lock probe requires Linux procfs'
  exit 0
fi
with_toolchain
export LAKE_REMOTE_EXEC_FALLBACK=local FAKE_CAS="$W/d13-cas" LAKE_CACHE_DIR="$W/d13-cache"
# d13-c and d13-d are P-3's trees, built here so that their Rx.A, like d13-b's, has no promotion yet
for name in a b c d; do
  tree="$W/d13-$name"
  mkdir "$tree"
  cp -r "$REMOTE_FIXTURES/lakefile.toml" "$REMOTE_FIXTURES/Rx.lean" "$REMOTE_FIXTURES/Rx" "$tree/"
  chmod -R u+w "$tree"
  FAKE_UNREACHABLE=1 service_at "d13-local-$name" "$tree" build Rx.A
done
check_lines() { test_cmd "$PYTHON" "$REMOTE_FIXTURES/lines_check.py" "$@"; }
for name in b c d; do
  check_lines "$W/d13-local-$name.jsonl" --modules Rx.A --expect 'Rx.A:result=local-cache,action=null,outputs=null'
done
dep=$(dep_hash "$W/d13-b/.lake/build/lib/lean/Rx/A.trace")
lock=$(echo "$LAKE_CACHE_DIR"/locks/*/"$dep")
test_exp -f "$lock"
barrier="$W/d13-barrier"
export LAKE_REMOTE_EXEC=grpc://fake:1
(cd "$W/d13-a" && export FAKE_INPUT_BARRIER="$barrier" FAKE_INPUT_BARRIER_TARGET=Rx.A \
  FAKE_LOG="$W/d13-a.requests" LAKE_REMOTE_EXEC_LOG="$W/d13-a.jsonl" && exec "$LAKE" build Rx.B) \
    > "$W/d13-a.out" 2>&1 &
pa=$!
if ! await_marker "$barrier.ready" "$pa"; then
  cat "$W/d13-a.out"
  wait "$pa" || true
  exit 1
fi
(cd "$W/d13-b" && export FAKE_LOG="$W/d13-b.requests" LAKE_REMOTE_EXEC_LOG="$W/d13-b.jsonl" \
  && exec "$LAKE" -v build Rx.B) > "$W/d13-b.out" 2>&1 &
pb=$!
# Release the promotion only after the waiting process has opened the input lock.
holds_lock() {
  "$PYTHON" -c 'import os, sys
fd_dir, lock = sys.argv[1:]
assert any(os.path.realpath(os.path.join(fd_dir, f)) == os.path.realpath(lock) for f in os.listdir(fd_dir))' "/proc/$1/fd" "$2"
}
locked=0
await_marker "$pb" d13-b holds_lock "$pb" "$lock" || locked=$?
touch "$barrier.go"
ra=0 rb=0
wait "$pa" || ra=$?
wait "$pb" || rb=$?
cat "$W/d13-a.out" "$W/d13-b.out"
test_exp "$locked" = 0
test_exp "$ra" = 0
test_exp "$rb" = 0
cat "$W/d13-a.requests" "$W/d13-b.requests" > "$W/d13-both.requests"
test_cmd_eq Rx.A module_runs d13-both Rx.A
match_text 'for another Lake process to build this input' "$W/d13-b.out"
for name in a b; do
  lazy_check service-files "$W/d13-$name" "$W/d13-a.requests" "$FAKE_CAS" Rx.A
  check_lines "$W/d13-$name.jsonl" --modules Rx.A,Rx.B \
    --expect 'Rx.A:result=stamp,action=null,outputs=null,code=null' --expect 'Rx.B:result=executed|cached'
done
test_cmd "$PYTHON" "$REMOTE_FIXTURES/probe_check.py" --fake "$W/d13-b.requests" "inputs=$FAKE_CAS"

# P-3: a later process on the same Lake cache restores Rx.A's promotion from its mapping, every entry of which is in the
# cache, instead of promoting Rx.A again (`Module.restorePromoted?`, d13-c). A note that a fetch found the hash that the
# mapping gives Rx.A's `.olean` wrong for the bytes of the record's digest (`Cache.wrongHashFile`, written here by hand)
# refuses that restore although the entry of that hash is there, which a restore takes with no fetch: Rx.A's promotion
# runs on the service, and the build succeeds (d13-d)
mapping=$(echo "$LAKE_CACHE_DIR"/outputs/*/"$(dep_hash "$W/d13-a/.lake/build/lib/lean/Rx/A.trace").json")
test_exp -f "$mapping"
service_at d13-c "$W/d13-c" build Rx.B
test_cmd_eq '' module_runs d13-c Rx.A
lazy_check service-files "$W/d13-c" "$W/d13-a.requests" "$FAKE_CAS" Rx.A
note=$(lazy_check wrong-hash-note "$mapping" olean)
test_exp -f "$LAKE_CACHE_DIR/artifacts/${note##*-}.olean"
mkdir -p "$LAKE_CACHE_DIR/wrong-hashes"
touch "$LAKE_CACHE_DIR/wrong-hashes/$note"
service_at d13-d "$W/d13-d" build Rx.B
test_cmd_eq Rx.A module_runs d13-d Rx.A
