#!/usr/bin/env bash
source ../common.sh
source ../resident-lib.sh

./clean.sh
resident_setup
TEST_DIR=$PWD
PYTHON=${PYTHON:-python3}
WORK=$PWD/work
mkdir -p "$WORK"

# References are first builds of new resident processes, never forced local builds.
export LAKE_RESIDENT_POD_MAX=2
export LAKE_ARTIFACT_CACHE=false LAKE_RESTORE_ARTIFACTS=false LAKE_USAGE_CUTOFF=0
unset LAKE_REMOTE_EXEC LAKE_REMOTE_CACHE LAKE_REMOTE_CACHE_QUEUE LAKE_KEPT_CHECKER LAKE_KEPT_EXCLUDE
SERVICE=0
PAIR=0

# build_in DIR TARGET...: bounded rbuild_bg/rwait, retaining the real Lake client pid.
# A timeout utility wrapped around Lake would put the timeout pid, not the client pid, in RB_PID.
build_in() {
  local dir=$1 previous=$PWD finished=0
  local -a envs=()
  shift
  if [ "$SERVICE" = 1 ]; then
    envs=("LAKE_REMOTE_EXEC=grpc://fake:1"
      "LAKE_REMOTE_EXEC_CLIENT=$TEST_DIR/../remoteExec/fake_lean_remote.py"
      "LAKE_REMOTE_EXEC_TOOLCHAIN=sha256:0000000000000000000000000000000000000000000000000000000000000001"
      "LAKE_REMOTE_EXEC_SYSROOT=$SYSROOT" "LAKE_REMOTE_EXEC_FALLBACK=fail"
      "LAKE_REMOTE_EXEC_LOG=$dir/remote.jsonl" "FAKE_CAS=$dir/cas" "FAKE_LOG=$dir/fake.jsonl"
      "LAKE_CACHE_DIR=$dir/cache")
  fi
  cd "$dir"
  rbuild_bg "${envs[@]}" -- -v "$@"
  for _ in $(seq 1200); do
    if ! kill -0 "$RB_PID" 2>/dev/null; then finished=1; break; fi
    sleep 0.1
  done
  if [ "$finished" != 1 ]; then
    kill -KILL "$RB_PID" 2>/dev/null || true
    fail "build in $dir exceeded 120 s"
  fi
  rwait "$RB_PID"
  cd "$previous"
  cat "$RB_OUT"
  expect_resident "$RB_PID" # With RESIDENT_OFF=1 this asserts handled:local, reason:off.
  [ "$(rfield "$RB_PID" exit)" = "$RB_EXIT" ] || fail "wrong logged exit for client $RB_PID"
}

expect_exit() {
  [ "$RB_EXIT" = "$1" ] || fail "client $RB_PID: expected exit $1, got $RB_EXIT"
}

new_case() {
  stop_residents
  CASE=$1
  echo "# residentReuse: $CASE"
  CASE_DIR=$WORK/$CASE
  LIVE=$CASE_DIR/live
  mkdir -p "$LIVE"
  cp -a "$TEST_DIR/lakefile.lean" "$TEST_DIR/P.lean" "$TEST_DIR/P" "$TEST_DIR/Pre.lean" \
    "$TEST_DIR/Pre" "$TEST_DIR/UsesPre.lean" "$TEST_DIR/Input.lean" "$TEST_DIR/Count.lean" "$TEST_DIR/data.txt" \
    "$LIVE/"
  chmod -R u+w "$LIVE"
  # A separate local cache for every case prevents a previous case repairing removed outputs.
  export LAKE_CACHE_DIR=$CASE_DIR/cache
  SERVICE=0
}

prime() {
  build_in "$LIVE" "$@"
  expect_exit 0
  LIVE_BUILDER=$(builder_of "$RB_PID")
  if [ "$RESIDENT_OFF" != 1 ]; then
    [ "$(rfield "$RB_PID" newProcess)" = true ] || fail "$CASE: prime did not start a process"
    [ "$(rfield "$RB_PID" keptModules)" = 0 ] || fail "$CASE: first build kept modules"
  fi
}

# compare_build EXIT TARGET...: copy the pre-build state (including the fake's CAS),
# build the live tree in its existing process, then build the copy in a fresh process.
compare_build() {
  local expected=$1 live_pid live_exit live_out reference reference_pid
  local -a extra=()
  shift
  PAIR=$((PAIR + 1))
  reference=$CASE_DIR/reference-$PAIR
  mkdir -p "$reference"
  cp -a "$LIVE/." "$reference/"
  chmod -R u+w "$reference"
  build_in "$LIVE" "$@"
  expect_exit "$expected"
  live_pid=$RB_PID live_exit=$RB_EXIT live_out=$RB_OUT
  if [ "$RESIDENT_OFF" != 1 ]; then
    [ "$(builder_of "$live_pid")" = "$LIVE_BUILDER" ] || fail "$CASE: live process changed"
    [ "$(rfield "$live_pid" newProcess)" = false ] || fail "$CASE: live build started another process"
    [ "$(rfield "$live_pid" reloaded)" = false ] || fail "$CASE: source/output change reloaded workspace"
  fi
  build_in "$reference" "$@"
  expect_exit "$expected"
  reference_pid=$RB_PID
  [ "$RB_EXIT" = "$live_exit" ] || fail "$CASE: reference and live exits differ"
  if [ "$RESIDENT_OFF" != 1 ]; then
    [ "$(rfield "$reference_pid" newProcess)" = true ] || fail "$CASE: reference reused a process"
    [ "$(rfield "$reference_pid" reloaded)" = true ] || fail "$CASE: reference did not load workspace"
    [ "$(rfield "$reference_pid" keptModules)" = 0 ] || fail "$CASE: reference kept a graph"
    [ "$(builder_of "$reference_pid")" != "$LIVE_BUILDER" ] || fail "$CASE: reference used live process"
  fi
  if [ "$SERVICE" = 1 ]; then extra+=(--service); fi
  if [ "$expected" != 0 ]; then extra+=(--failed); fi
  test_cmd "$PYTHON" "$TEST_DIR/compare.py" "$LIVE" "$reference" "$live_out" "$RB_OUT" "${extra[@]}"
  # Keep the original process for the next probe, without leaving idle reference processes.
  if [ "$RESIDENT_OFF" != 1 ]; then
    local reference_builder
    reference_builder=$(builder_of "$reference_pid")
    kill -TERM "$reference_builder"
    wait_gone "$reference_builder" 5
  fi
  LAST_LIVE_PID=$live_pid
  LAST_LIVE_OUT=$live_out
  LAST_REFERENCE=$reference
}

new_case noChange
prime P
compare_build 0 P
if [ "$RESIDENT_OFF" != 1 ]; then
  # P, P.A and P.B all return derived facets from the preceding graph.
  [ "$(rfield "$LAST_LIVE_PID" keptModules)" = 3 ] || fail 'noChange: expected exactly three kept modules'
fi
# More than one derived facet of one module still counts as one kept module.
build_in "$LIVE" countProbe
expect_exit 0
compare_build 0 countProbe
if [ "$RESIDENT_OFF" != 1 ]; then
  [ "$(rfield "$LAST_LIVE_PID" keptModules)" = 1 ] || fail 'noChange: three Count facets must count as one module'
fi

new_case edit
prime P
printf 'module\n\n/-! LINUX-2856: a changed leaf value. -/\n\npublic section\n\ndef A.value : Nat := 2\n' > "$LIVE/P/A.lean"
compare_build 0 P
match_text 'Built P.A' "$LAST_LIVE_OUT"

new_case newSource
prime P
printf 'module\n\n/-! LINUX-2856: a source discovered after the first build. -/\n\npublic section\n\ndef newValue : Nat := 7\n' > "$LIVE/P/New.lean"
printf 'module\n\nimport P.B\nimport P.New\n\n/-! LINUX-2856: root after adding a new source. -/\n\npublic section\n\ndef rootValue : Nat := B.value + newValue\n' > "$LIVE/P.lean"
compare_build 0 P
match_text 'Built P.New' "$LAST_LIVE_OUT"

new_case deleted
prime P
rm "$LIVE/P/A.lean"
compare_build 1 P
match_text 'P.A' "$LAST_LIVE_OUT"

new_case renamed
prime P
mv "$LIVE/P/A.lean" "$LIVE/P/C.lean"
printf 'module\n\n/-! LINUX-2856: a renamed leaf module. -/\n\npublic section\n\ndef C.value : Nat := 1\n' > "$LIVE/P/C.lean"
printf 'module\n\nimport P.C\n\n/-! LINUX-2856: importer after renaming its leaf. -/\n\npublic section\n\ndef B.value : Nat := C.value + 1\n' > "$LIVE/P/B.lean"
compare_build 0 P
match_text 'Built P.C' "$LAST_LIVE_OUT"

new_case oleanRemoved
prime P
rm "$LIVE/.lake/build/lib/lean/P/A.olean"
compare_build 0 P
test_exp -s "$LIVE/.lake/build/lib/lean/P/A.olean"
match_text 'Built P.A' "$LAST_LIVE_OUT"

new_case touchedSource
prime P
# A kept presetup must refresh its source time even when the content hash is unchanged.
touch -d @1000000000 "$LIVE/P/A.lean"
test_exp "$(stat -c %Y "$LIVE/P/A.lean")" = 1000000000
rm "$LIVE/.lake/build/lib/lean/P/A.olean"
compare_build 0 P
test_exp -s "$LIVE/.lake/build/lib/lean/P/A.olean"
match_text 'Built P.A' "$LAST_LIVE_OUT"
no_match_text 'source file was modified during the build' "$LAST_LIVE_OUT"

new_case dynlibRemoved
prime Pre
# A module dynlib is named after the package (`resident_reuse`, with `_` escaped as `__`) and the module
dynlib=$LIVE/.lake/build/lib/lean/resident__reuse_Pre_A.$SHARED_LIB_EXT
test_exp -s "$dynlib"
rm "$dynlib"
compare_build 0 Pre
test_exp -s "$dynlib"
match_text 'Built Pre.A:dynlib' "$LAST_LIVE_OUT"

new_case precompiledImportOneWorker
# A kept job of UsesPre fetches Pre's shared library after it waits for a job, and that fetch waits in
# turn (`LeanLib.recBuildShared`, `recCollectLocalModules`). With one worker thread, a kept job that
# ran its later fetches inside the waited job's thread (a `sync` task) left no worker for them.
export LEAN_NUM_THREADS=1
prime UsesPre
compare_build 0 UsesPre
[ "$(rfield "$LAST_LIVE_PID" keptModules)" -gt 0 ] || fail "$CASE: the second build kept no module"
unset LEAN_NUM_THREADS

new_case inputFileChanged
prime Input
printf 'two\n' > "$LIVE/data.txt"
# The old theorem says "one"; accepting a kept input/derived facet would wrongly pass.
compare_build 1 Input
match_text 'Input.lean' "$LAST_LIVE_OUT"
match_text 'Building Input' "$LAST_LIVE_OUT"

new_case facetOverride
# The lakefile replaces a built-in facet, but only the marker changes between builds.
printf 'one\n' > "$LIVE/marker.txt"
prime P observeDepHash
first=$(cat "$LIVE/observed-depHash.txt")
printf 'two\n' > "$LIVE/marker.txt"
compare_build 0 P observeDepHash
test_exp "$(cat "$LIVE/observed-depHash.txt")" != "$first"
test_cmd cmp "$LIVE/observed-depHash.txt" "$LAST_REFERENCE/observed-depHash.txt"

new_case traceEdited
prime P
# tests/lake/tests/trace/test.sh also overwrites a valid trace with an empty line.
# The byte hash, not a remembered parse or source stamp, must decide what is read.
printf '\n' > "$LIVE/.lake/build/lib/lean/P/A.trace"
compare_build 0 P
match_text 'Built P.A' "$LAST_LIVE_OUT"

new_case rehash
prime P
hash_file=$LIVE/.lake/build/lib/lean/P/A.olean.hash
test_exp -f "$hash_file"
cp "$hash_file" "$CASE_DIR/original.hash"
printf '0000000000000000' > "$hash_file"
compare_build 0 --rehash P
# --rehash computes from the artifact, not the forged sidecar or the old graph.
test_cmd cmp "$CASE_DIR/original.hash" "$hash_file"

new_case serviceLog
SERVICE=1
SYSROOT=$("$LAKE" env printenv LEAN_SYSROOT)
prime P
# Truncating the file does not change any environment variable or workspace input.
# The copy gets this same empty log and the same pre-build CAS contents.
: > "$LIVE/remote.jsonl"
compare_build 0 P

resident_end
