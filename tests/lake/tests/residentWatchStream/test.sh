#!/usr/bin/env bash
# The streamed watch log (LAKE_RESIDENT_WATCH_LOG): a keep writes each candidate line of the link record's read to a
# pending file beside the log, `<log>.pending-<pid>-<startAt>` (the process's pid and its build's `startAt`), as the
# read makes it, and its publish copies that file into the log, appends the build's object and removes the file.
#
# RESIDENT_WATCH_STREAM_CASES='<case> ...' runs only the named cases (default: every case). Each case runs alone, in a
# run of this script of its own (RESIDENT_WATCH_STREAM_CASE=<case>), and the test fails after the last one where any
# failed:
# - `streamed`: with the keep held after its read (LAKE_RESIDENT_WATCH_HOLD_KEEP=filter:<file>), one pending file, of
#   the build's process and start, holds the candidate lines, and the log holds none of them and no build object; after
#   the release the log has gained exactly the pending file's bytes, then the build object, whose `keep.candidates`
#   counts those lines, and the pending file is gone.
# - `stopped`: a second build stops that held keep: the stopped keep's pending file is gone when the second build ends,
#   the log holds no candidate line, and once the second build's keep has published no pending file is left.
# - `deadPending`: a file named as the pending file of another process, which has ended, lies beside the log before the
#   process's first build: no line of it reaches the log, and the file stays as it was.
# - `guard`: the log of a fixed scenario (the process's first build, its walk and check, then a build that reuses every
#   module), each time, id, device, inode, the walk's `lstat` count and the case's directory masked (mask.py), equals
#   expected.jsonl byte for byte.
#
# Each case builds the fixture `plain` in its tree and a second tree that shares only W.A with it, both with a fresh
# Lake (LAKE_RESIDENT=0) on one Lake cache with the artifact cache on: W.A's outputs in the first tree then have a third
# link, which the second tree's Lake recorded, so the first tree's keep reads them as candidates, with names, and only
# W.A's unit gives candidates, so that their order does not depend on the keep's chunks. With the process off
# (LAKE_RESIDENT=0) a case builds its trees, then its tree once more, the build that its process would run: each build
# must run in its client, with `reason: off`, and no record may be left (`resident_end`). Off Linux, where the watch is
# unavailable, a case prints `SKIP:`.
ALL_CASES=(streamed stopped deadPending guard)
if [ -z "${RESIDENT_WATCH_STREAM_CASE:-}" ]; then
  ./clean.sh
  failed=()
  for c in ${RESIDENT_WATCH_STREAM_CASES:-${ALL_CASES[*]}}; do
    rc=0
    RESIDENT_WATCH_STREAM_CASE=$c ./test.sh || rc=$?
    echo "residentWatchStream case $c: exit $rc"
    if [ "$rc" != 0 ]; then failed+=("$c"); fi
  done
  if [ ${#failed[@]} -gt 0 ]; then echo "FAIL: residentWatchStream cases ${failed[*]}"; exit 1; fi
  exit 0
fi
CASE=$RESIDENT_WATCH_STREAM_CASE
source ../common.sh
source ../resident-lib.sh

if [ "$UNAME" != Linux ]; then
  echo "SKIP: residentWatchStream $CASE: the watch is unavailable off Linux"
  exit 0
fi

resident_setup
PYTHON=${PYTHON:-python3}
export LAKE_RESIDENT_POD_MAX=2 LAKE_RESIDENT_IDLE=600
export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
unset LAKE_REMOTE_EXEC LAKE_REMOTE_CACHE LAKE_REMOTE_CACHE_QUEUE LAKE_KEPT_CHECKER LAKE_KEPT_EXCLUDE \
  LAKE_RESIDENT_ENV_IGNORE LAKE_RESIDENT_WATCH LAKE_RESIDENT_WATCH_MAX_NAMED LAKE_RESIDENT_WATCH_DRAIN_HOLD \
  LAKE_RESIDENT_WATCH_NO_DTYPE LAKE_RESIDENT_WATCH_HOLD_WALK LAKE_RESIDENT_WATCH_HOLD_CHECK \
  LAKE_RESIDENT_WATCH_HOLD_NOTIFY LAKE_RESIDENT_WATCH_HOLD_RETIRED LAKE_RESIDENT_WATCH_HOLD_KEEP LAKE_LINK_CARRY_LOG
CASE_DIR=$RESIDENT_TEST_DIR/work/$CASE
TREE=$CASE_DIR/tree
# The case's watch log, which no watch covers; the fresh builds append to a log of their own
LOG=$CASE_DIR/watch.jsonl
export LAKE_RESIDENT_WATCH_LOG=$LOG LAKE_CACHE_DIR=$CASE_DIR/cache
BUILDER=

stream_cleanup() {
  local rc=$?
  set +e
  # A held keep goes on, so that the process ends on the trap's SIGTERM
  touch "$CASE_DIR/keep.go"
  (exit "$rc")
  resident_cleanup
}
trap stream_cleanup EXIT

# cfail MESSAGE: fails the case with MESSAGE
cfail() { fail "residentWatchStream $CASE: $*"; }

# olean MODULE [TREE]: the path of MODULE's `.olean` in TREE (default the case's tree)
olean() { printf '%s/.lake/build/lib/lean/%s.olean\n' "${2:-$TREE}" "${1//.//}"; }

# fresh_build: a fresh Lake's build here (LAKE_RESIDENT=0), which must succeed
fresh_build() {
  build LAKE_RESIDENT=0 "LAKE_RESIDENT_WATCH_LOG=$CASE_DIR/fresh.jsonl" --
  cat "$RB_OUT"
  want_exit 0
  expect_local "$RB_PID" off
}

# trees: the case's tree (TREE, a copy of `plain`) and CASE_DIR/second (the same less W.B, with a root that imports
# W.A), each built by a fresh Lake; the second build restores W.A's outputs from the cache, linked, and no other
# module's. The current directory becomes the tree.
trees() {
  mkdir -p "$CASE_DIR"
  cp -a "$RESIDENT_TEST_DIR/plain" "$TREE"
  cp -a "$RESIDENT_TEST_DIR/plain" "$CASE_DIR/second"
  # CI checks out tracked files read-only
  chmod -R u+w "$TREE" "$CASE_DIR/second"
  rm "$CASE_DIR/second/W/B.lean"
  put "$CASE_DIR/second/W.lean" 'import W.A\n'
  (cd "$TREE" && fresh_build)
  (cd "$CASE_DIR/second" && fresh_build)
  test_exp "$(olean W.A)" -ef "$(olean W.A "$CASE_DIR/second")"
  cd "$TREE"
}

# resident_build: `lake build` here in the case's process (with the process off, in its client, with `reason: off`),
# which must succeed; BUILDER is its process. Where its line gives `watch: unavailable`, the case prints `SKIP:` and
# passes.
resident_build() {
  build --
  cat "$RB_OUT"
  want_exit 0
  expect_resident "$RB_PID"
  BUILDER=$(builder_of "$RB_PID")
  if [ "$(rfield "$RB_PID" watch)" = unavailable ]; then
    echo "SKIP: residentWatchStream $CASE: the watch is unavailable"
    exit 0
  fi
}

# off_case: the case with the process off: its trees, then the build that its process would run, each in its client
off_case() {
  trees
  resident_build
}

# settle: waits (at most 60 s) until the case's process reads idle, which it does once its last build's keep has ended
settle() {
  local rec
  rec=$(resident_record "$BUILDER") || cfail "no record names the process $BUILDER"
  wait_rec_state "$rec" idle 60 || cfail "the process $BUILDER does not read idle within 60 s"
}

# pending_files: each file beside the log named as a pending file, one to a line
pending_files() {
  local f
  for f in "$LOG".pending-*; do
    if [ -e "$f" ]; then printf '%s\n' "$f"; fi
  done
  return 0
}
has_pending() { [ -n "$(pending_files)" ]; }

# kinds FILE KIND: the count of FILE's lines of kind KIND
kinds() { jq -s --arg k "$2" 'map(select(.kind == $k)) | length' "$1"; }

# held_keep: the process's first build, with its keep held after its read until CASE_DIR/keep.go exists; once the read
# has written its pending file, PENDING is that file
held_keep() {
  export LAKE_RESIDENT_WATCH_HOLD_KEEP=filter:$CASE_DIR/keep.go
  resident_build
  poll 30 has_pending || cfail "the keep, held after its read, has no pending file beside the watch log"
  # The read writes the file of this tree's few lines at its end, and the keep reaches the hold within milliseconds
  sleep 2
  PENDING=$(pending_files)
  [ "$(wc -l <<<"$PENDING")" = 1 ] || cfail "more than one pending file: $PENDING"
}

case_streamed() {
  local n start size from obj
  trees
  held_keep
  [[ ${PENDING##*/} =~ ^watch\.jsonl\.pending-([0-9]+)-([0-9]+)$ ]] ||
    cfail "the pending file's name ${PENDING##*/} is not watch.jsonl.pending-<pid>-<startAt>"
  [ "${BASH_REMATCH[1]}" = "$BUILDER" ] ||
    cfail "the pending file ${PENDING##*/} names the pid ${BASH_REMATCH[1]}, not the builder's, $BUILDER"
  start=${BASH_REMATCH[2]}
  n=$(jq -s 'length' "$PENDING") || cfail "the pending file holds a line that is no JSON: $(cat "$PENDING")"
  [ "$n" -ge 1 ] || cfail "the pending file holds no line"
  [ "$(jq -s 'all(.[]; .kind == "candidate")' "$PENDING")" = true ] ||
    cfail "the pending file holds a line that is no candidate line: $(cat "$PENDING")"
  [ "$(jq -s '[.[] | select(.path | endswith("/W/A.olean"))] | length' "$PENDING")" = 1 ] ||
    cfail "the pending file holds no candidate line of W.A's .olean: $(cat "$PENDING")"
  [ "$(kinds "$LOG" candidate)" = 0 ] || cfail "the watch log holds candidate lines while the keep is held"
  [ "$(kinds "$LOG" build)" = 0 ] || cfail "the watch log holds a build object while the keep is held"
  cp "$PENDING" "$CASE_DIR/pending.held"
  size=$(fsize "$CASE_DIR/pending.held")
  from=$(fsize "$LOG")
  touch "$CASE_DIR/keep.go"
  settle
  [ ! -e "$PENDING" ] || cfail "the pending file ${PENDING##*/} is left after the keep's publish"
  [ -z "$(pending_files)" ] || cfail "pending files are left after the keep's publish: $(pending_files)"
  tail -c +$((from + 1)) "$LOG" > "$CASE_DIR/gained"
  head -c "$size" "$CASE_DIR/gained" > "$CASE_DIR/gained.lines"
  cmp "$CASE_DIR/gained.lines" "$CASE_DIR/pending.held" ||
    cfail "the bytes that the watch log gained at the publish do not start with the pending file's"
  tail -c +$((size + 1)) "$CASE_DIR/gained" > "$CASE_DIR/gained.rest"
  obj=$(head -n 1 "$CASE_DIR/gained.rest")
  [ "$(jq -r --argjson s "$start" --argjson n "$n" \
    '.kind == "build" and (.stopped | not) and .startAt == $s and .keep.candidates == $n' <<<"$obj")" = true ] ||
    cfail "the line after the candidate lines is not this build's object with keep.candidates $n: $obj"
  [ "$(kinds "$CASE_DIR/gained.rest" candidate)" = 0 ] || cfail "a candidate line follows the build object"
}

case_stopped() {
  trees
  held_keep
  # The second build stops the held keep; its own keep, held too, then holds its candidate lines
  resident_build
  [ "$(rfield "$RB_PID" keepStopped)" = true ] || cfail "the second build's line does not give keepStopped: true"
  [ ! -e "$PENDING" ] || cfail "the stopped keep left its pending file ${PENDING##*/}"
  [ "$(kinds "$LOG" candidate)" = 0 ] || cfail "the watch log holds candidate lines after the stopped keep"
  [ "$(jq -s -r 'map(select(.kind == "build" and .stopped == true) | .stopPoint) | join(",")' "$LOG")" = filter ] ||
    cfail "the watch log does not hold one stopped build object, stopped at filter"
  [ "$(kinds "$LOG" keepStopped)" = 1 ] || cfail "the watch log does not hold one keepStopped line"
  touch "$CASE_DIR/keep.go"
  settle
  [ -z "$(pending_files)" ] || cfail "pending files are left after the second build's keep: $(pending_files)"
  [ "$(kinds "$LOG" candidate)" -ge 1 ] || cfail "the second build's keep published no candidate line"
}

case_deadPending() {
  local dead file
  trees
  ( exit 0 ) &
  dead=$!
  wait "$dead"
  ! proc_alive "$dead" || cfail "the process $dead still runs"
  file=$LOG.pending-$dead-$(($(now_ms) - 60000))
  printf '%s\n' '{"key":"dead","kind":"candidate","names":[],"path":"/a/dead/process"}' > "$file"
  cp "$file" "$CASE_DIR/dead.copy"
  resident_build
  settle
  [ "$(kinds "$LOG" candidate)" -ge 1 ] || cfail "the keep published no candidate line"
  [ "$(jq -s 'map(select(.path? == "/a/dead/process")) | length' "$LOG")" = 0 ] ||
    cfail "the dead process's pending line reached the watch log"
  cmp "$file" "$CASE_DIR/dead.copy" || cfail "the dead process's pending file changed"
  [ "$(pending_files)" = "$file" ] || cfail "pending files beside the log: $(pending_files)"
}

case_guard() {
  trees
  resident_build
  settle
  wait_watch_on
  resident_build
  settle
  "$PYTHON" "$RESIDENT_TEST_DIR/mask.py" "$LOG" "$CASE_DIR" "$(realpath "$CASE_DIR")" > "$CASE_DIR/masked.jsonl"
  if ! cmp -s "$RESIDENT_TEST_DIR/expected.jsonl" "$CASE_DIR/masked.jsonl"; then
    diff -u "$RESIDENT_TEST_DIR/expected.jsonl" "$CASE_DIR/masked.jsonl" || true
    echo "--- the masked watch log:"
    cat "$CASE_DIR/masked.jsonl"
    echo "--- the watch log:"
    cat "$LOG"
    cfail "the masked watch log differs from expected.jsonl"
  fi
}

echo "# residentWatchStream: $CASE"
if resident_on; then "case_$CASE"; else off_case; fi
resident_end
echo "residentWatchStream $CASE: passed"
