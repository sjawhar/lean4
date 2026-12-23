#!/usr/bin/env bash
source ../common.sh
source ../resident-lib.sh

./clean.sh

# The process and its record are read from Linux's /proc
if [ "$UNAME" != Linux ]; then
  echo "Skipping test: the resident Lake process is read through Linux's /proc"
  exit 0
fi

resident_setup
PYTHON=${PYTHON:-python3}
WORK=$PWD/work
mkdir -p "$WORK"

# References are first builds of new resident processes, never forced local builds.
export LAKE_RESIDENT_POD_MAX=2
export LAKE_ARTIFACT_CACHE=false LAKE_RESTORE_ARTIFACTS=false LAKE_USAGE_CUTOFF=0
unset LAKE_REMOTE_EXEC LAKE_REMOTE_CACHE LAKE_REMOTE_CACHE_QUEUE LAKE_KEPT_CHECKER LAKE_KEPT_EXCLUDE
PAIR=0

# build_in DIR TARGET...: `rbuild_bg` and `await_client` (120 s) in DIR, retaining the real Lake client pid.
# A timeout utility wrapped around Lake would put the timeout pid, not the client pid, in RB_PID.
build_in() {
  local dir=$1 previous=$PWD
  local -a envs=()
  shift
  if [ "$SERVICE" = 1 ]; then
    envs=("LAKE_REMOTE_EXEC=grpc://fake:1"
      "LAKE_REMOTE_EXEC_CLIENT=$RESIDENT_TEST_DIR/../remoteExec/fake_lean_remote.py"
      "LAKE_REMOTE_EXEC_TOOLCHAIN=sha256:0000000000000000000000000000000000000000000000000000000000000001"
      "LAKE_REMOTE_EXEC_SYSROOT=$SYSROOT" "LAKE_REMOTE_EXEC_FALLBACK=fail"
      "LAKE_REMOTE_EXEC_LOG=$dir/remote.jsonl" "FAKE_CAS=$dir/cas" "FAKE_LOG=$dir/fake.jsonl"
      "LAKE_CACHE_DIR=$dir/cache")
  fi
  cd "$dir"
  rbuild_bg "${envs[@]}" -- -v "$@"
  await_client "$RB_PID" 120
  cd "$previous"
  cat "$RB_OUT"
  expect_resident "$RB_PID" # With RESIDENT_OFF=1 this asserts handled:local, reason:off.
  [ "$(rfield "$RB_PID" exit)" = "$RB_EXIT" ] || fail "wrong logged exit for client $RB_PID"
}

new_case() {
  stop_residents
  CASE=$1
  echo "# residentReuse: $CASE"
  CASE_DIR=$WORK/$CASE
  LIVE=$CASE_DIR/live
  mkdir -p "$LIVE"
  cp -a "$RESIDENT_TEST_DIR/lakefile.lean" "$RESIDENT_TEST_DIR/P.lean" "$RESIDENT_TEST_DIR/P" \
    "$RESIDENT_TEST_DIR/Pre.lean" "$RESIDENT_TEST_DIR/Pre" "$RESIDENT_TEST_DIR/Input.lean" \
    "$RESIDENT_TEST_DIR/Count.lean" "$RESIDENT_TEST_DIR/data.txt" "$LIVE/"
  chmod -R u+w "$LIVE"
  # A separate local cache for every case prevents a previous case repairing removed outputs.
  export LAKE_CACHE_DIR=$CASE_DIR/cache
  SERVICE=0
  # Each case starts with the watch at its default; the cases below that export LAKE_RESIDENT_WATCH=0 test the process
  # without the watch
  unset LAKE_RESIDENT_WATCH
}

prime() {
  build_in "$LIVE" "$@"
  want_exit 0
  LIVE_BUILDER=$(builder_of "$RB_PID")
  if resident_on; then
    [ "$(rfield "$RB_PID" newProcess)" = true ] || fail "$CASE: prime did not start a process"
  fi
}

# compare_build EXIT TARGET...: copy the pre-build state (including the fake's CAS),
# build the live tree in its existing process, then build the copy in a fresh process.
compare_build() {
  local expected=$1 live_pid live_out reference reference_pid
  local -a extra=()
  shift
  PAIR=$((PAIR + 1))
  reference=$CASE_DIR/reference-$PAIR
  mkdir -p "$reference"
  cp -a "$LIVE/." "$reference/"
  chmod -R u+w "$reference"
  build_in "$LIVE" "$@"
  want_exit "$expected"
  live_pid=$RB_PID live_out=$RB_OUT
  if resident_on; then
    [ "$(builder_of "$live_pid")" = "$LIVE_BUILDER" ] || fail "$CASE: live process changed"
    [ "$(rfield "$live_pid" newProcess)" = false ] || fail "$CASE: live build started another process"
  fi
  build_in "$reference" "$@"
  want_exit "$expected"
  reference_pid=$RB_PID
  if resident_on; then
    [ "$(rfield "$reference_pid" newProcess)" = true ] || fail "$CASE: reference reused a process"
    [ "$(builder_of "$reference_pid")" != "$LIVE_BUILDER" ] || fail "$CASE: reference used live process"
  fi
  if [ "$SERVICE" = 1 ]; then extra+=(--service); fi
  if [ "$expected" != 0 ]; then extra+=(--failed); fi
  test_cmd "$PYTHON" "$RESIDENT_TEST_DIR/compare.py" "$LIVE" "$reference" "$live_out" "$RB_OUT" "${extra[@]}"
  # Keep the original process for the next probe, without leaving idle reference processes.
  if resident_on; then
    local reference_builder
    reference_builder=$(builder_of "$reference_pid")
    kill -TERM "$reference_builder"
    wait_gone "$reference_builder" 5
  fi
  LAST_LIVE_OUT=$live_out
  LAST_REFERENCE=$reference
}

# rstatus DIR [NAME=VALUE ...]: `lake resident status` in DIR, with the given environment, ended after 10 s; sets
# ST_OUT (its standard output) and ST_EXIT
rstatus() {
  local dir=$1
  shift
  set +e
  ST_OUT=$(cd "$dir" && env "$@" timeout 10 "$LAKE" resident status)
  ST_EXIT=$?
  set -e
  echo "lake resident status in $dir: exit $ST_EXIT, output '$ST_OUT'"
}

# status_zero DIR: the process of DIR (LIVE_BUILDER) holds no job and no store of its builds once its record reads idle,
# since it frees what a build held after the build's `exit` frame (with the process off, no process answers: exit 1, no
# output)
status_zero() {
  if resident_on; then wait_idle "$LIVE_BUILDER"; fi
  rstatus "$@"
  if ! resident_on; then
    [ "$ST_EXIT" = 1 ] && [ -z "$ST_OUT" ] || fail "$CASE: with the process off, status must exit 1 and print nothing"
  else
    [ "$ST_EXIT" = 0 ] && [[ ${ST_OUT%%$'\n'*} =~ ^jobResults=0\ storeEntries=0\ builds=[0-9]+\ buildCap=[0-9]+$ ]] ||
      fail "$CASE: between builds, status must print jobResults=0 storeEntries=0 first"
    [[ ${ST_OUT#*$'\n'} =~ ^memoryReads=[0-9]+\ memoryReadAtMs=[0-9]+\ memoryReadMs=[0-9]+$ ]] ||
      fail "$CASE: status must finish with its memory read counts and times: $ST_OUT"
  fi
}

# held_fail DIR MESSAGE: opens the barrier of the held build in DIR, then fails
held_fail() {
  touch "$1/barrier.open"
  fail "$2"
}

# start_held DIR: starts `lake build held` in DIR in the background (HELD_PID, HELD_OUT) and waits up to 120 s until its
# target waits at the barrier
start_held() {
  local dir=$1 previous=$PWD
  rm -f "$dir/held.started" "$dir/barrier.open"
  cd "$dir"
  rbuild_bg -- held
  cd "$previous"
  HELD_PID=$RB_PID HELD_OUT=$RB_OUT
  for _ in $(seq 1200); do
    if [ -f "$dir/held.started" ]; then return 0; fi
    if ! kill -0 "$HELD_PID" 2>/dev/null; then break; fi
    sleep 0.1
  done
  cat "$HELD_OUT"
  held_fail "$dir" "$CASE: the target held did not reach its barrier"
}

# status_held DIR [NAME=VALUE ...]: while the held build of DIR waits at its barrier, the process answers at once,
# without that build's turn, with both counts above 0 (with the process off, no process answers)
status_held() {
  rstatus "$@"
  if ! resident_on; then
    [ "$ST_EXIT" = 1 ] && [ -z "$ST_OUT" ] ||
      held_fail "$1" "$CASE: with the process off, status must exit 1 and print nothing"
  else
    [ "$ST_EXIT" = 0 ] &&
      [[ ${ST_OUT%%$'\n'*} =~ ^jobResults=([0-9]+)\ storeEntries=([0-9]+)\ builds=[0-9]+\ buildCap=[0-9]+$ ]] ||
      held_fail "$1" "$CASE: status did not answer while a build waited at its barrier"
    [ "${BASH_REMATCH[1]}" -gt 0 ] && [ "${BASH_REMATCH[2]}" -gt 0 ] ||
      held_fail "$1" "$CASE: the build holds a finished module, but status printed $ST_OUT"
    [[ ${ST_OUT#*$'\n'} =~ ^memoryReads=[0-9]+\ memoryReadAtMs=[0-9]+\ memoryReadMs=[0-9]+$ ]] ||
      held_fail "$1" "$CASE: status must finish with its memory read counts and times: $ST_OUT"
  fi
  [ ! -e "$1/barrier.open" ] && kill -0 "$HELD_PID" 2>/dev/null ||
    held_fail "$1" "$CASE: the held build ended during the status query"
}

# release_held DIR: opens the barrier and waits for the held build, which must succeed
release_held() {
  touch "$1/barrier.open"
  rwait "$HELD_PID"
  cat "$HELD_OUT"
  [ "$RB_EXIT" = 0 ] || fail "$CASE: the held build exited $RB_EXIT"
  expect_resident "$HELD_PID"
}

new_case noChange
export LAKE_RESIDENT_WATCH=0
# The second build's job lines and outputs are those of a new resident process's first build (compare.py)
prime P
compare_build 0 P
build_in "$LIVE" countProbe
want_exit 0
compare_build 0 countProbe

new_case everyBuildRuns
export LAKE_RESIDENT_WATCH=0
# A custom target and a library facet run at each build: the second build in the process appends their lines again,
# as the reference's second build, in a new process, does
prime P runTarget P:runFacet
compare_build 0 P runTarget P:runFacet
for tree in "$LIVE" "$LAST_REFERENCE"; do
  test_exp "$(grep -cx 'target runTarget' "$tree/runs.txt")" = 2
  test_exp "$(grep -cx 'facet P:runFacet' "$tree/runs.txt")" = 2
done

new_case edit
prime P
printf 'module\n\n/-! A changed leaf value. -/\n\npublic section\n\ndef A.value : Nat := 2\n' > "$LIVE/P/A.lean"
compare_build 0 P
match_text 'Built P.A' "$LAST_LIVE_OUT"

new_case newSource
prime P
printf 'module\n\n/-! A source discovered after the first build. -/\n\npublic section\n\ndef newValue : Nat := 7\n' > "$LIVE/P/New.lean"
printf 'module\n\nimport P.B\nimport P.New\n\n/-! Root after adding a new source. -/\n\npublic section\n\ndef rootValue : Nat := B.value + newValue\n' > "$LIVE/P.lean"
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
printf 'module\n\n/-! A renamed leaf module. -/\n\npublic section\n\ndef C.value : Nat := 1\n' > "$LIVE/P/C.lean"
printf 'module\n\nimport P.C\n\n/-! Importer after renaming its leaf. -/\n\npublic section\n\ndef B.value : Nat := C.value + 1\n' > "$LIVE/P/B.lean"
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

new_case editDuringLoad
export LAKE_RESIDENT_WATCH=0
# An edit of the lakefile while the process's load of it holds, after the load has read it: that build runs the
# lakefile that its load read, and the next build runs the edited lakefile, as a fresh Lake does. The hold is in the
# lakefile's elaboration, where `load.hold` exists.
cat > "$LIVE/lakefile.lean" <<'EOF'
import Lake
open System Lake DSL

package edit_during_load

def loadValue : String := "one"

-- Where `load.hold` exists, writes `load.held` and waits (at most 120 s) until `load.go` exists
def loadHold : Unit := run_io do
  if ← (__dir__ / "load.hold").pathExists then
    IO.FS.writeFile (__dir__ / "load.held") ""
    for _ in [0:1200] do
      if ← (__dir__ / "load.go").pathExists then return
      IO.sleep 100

target loadValueOut pkg : Unit := Job.async do
  IO.FS.writeFile (pkg.dir / "load-value.txt") loadValue
EOF
touch "$LIVE/load.hold"
previous=$PWD
cd "$LIVE"
rbuild_bg -- loadValueOut
cd "$previous"
held=$RB_PID held_out=$RB_OUT
poll 120 test -e "$LIVE/load.held" || { cat "$held_out"; fail "$CASE: the load did not reach its hold"; }
sed 's/"one"/"two"/' "$LIVE/lakefile.lean" > "$LIVE/lakefile.lean.new"
mv "$LIVE/lakefile.lean.new" "$LIVE/lakefile.lean"
rm "$LIVE/load.hold"
touch "$LIVE/load.go"
await_client "$held" 120
cat "$held_out"
[ "$RB_EXIT" = 0 ] || fail "$CASE: the held build exited $RB_EXIT"
expect_resident "$held"
test_exp "$(cat "$LIVE/load-value.txt")" = one
build_in "$LIVE" loadValueOut
want_exit 0
[ "$(cat "$LIVE/load-value.txt")" = two ] ||
  fail "$CASE: the build after an edit of the lakefile during the load ran the lakefile from before the edit"

new_case checkoutDuringLoad
export LAKE_RESIDENT_WATCH=0
# A `git checkout` in a dependency while the load holds in that dependency's lakefile, which the load elaborates after
# it has read the repository's state: the next build gives the dependency the manifest's revision again, as a fresh
# Lake does. Before that, a load that changes nothing leaves a workspace that the next build keeps. Each load here
# elaborates the lakefiles again, since their configuration `.olean` files are gone.
git_c() { git -c user.name=test -c user.email=test@example.com "$@"; }
origin=$CASE_DIR/origin
mkdir -p "$origin"
cat > "$origin/lakefile.lean" <<EOF
import Lake
open System Lake DSL

package gitDep

-- Where dep.hold exists, writes dep.held and waits (at most 120 s) until dep.go exists
def depHold : Unit := run_io do
  let dir : FilePath := "$CASE_DIR"
  if ← (dir / "dep.hold").pathExists then
    IO.FS.writeFile (dir / "dep.held") ""
    for _ in [0:1200] do
      if ← (dir / "dep.go").pathExists then return
      IO.sleep 100
EOF
printf 'one\n' > "$origin/data.txt"
git_c -C "$origin" init -q
git_c -C "$origin" add .
git_c -C "$origin" commit -qm one
rev1=$(git -C "$origin" rev-parse HEAD)
printf 'two\n' > "$origin/data.txt"
git_c -C "$origin" commit -qam two
rev2=$(git -C "$origin" rev-parse HEAD)
cat > "$LIVE/lakefile.lean" <<EOF
import Lake
open System Lake DSL

package checkout_during_load

require gitDep from git "$origin" @ "$rev1"

target depData pkg : Unit := Job.async do
  let some dep ← findPackageByName? \`gitDep | error "checkoutDuringLoad: no gitDep"
  IO.FS.writeFile (pkg.dir / "dep-data.txt") (← IO.FS.readFile (dep.dir / "data.txt"))
EOF
dep=$LIVE/.lake/packages/gitDep
build_in "$LIVE" depData
want_exit 0
test_exp "$(cat "$LIVE/dep-data.txt")" = one
# The clone may hold no more than the manifest's revision needs; rev2 is the tip of origin's branch
git -C "$dep" fetch -q origin
find "$LIVE/.lake/config" -name '*.olean' -delete
build_in "$LIVE" depData
want_exit 0
build_in "$LIVE" depData
want_exit 0
if resident_on; then
  [ "$(rfield "$RB_PID" reloaded)" = false ] ||
    fail "$CASE: a load that changed no input and no repository left no workspace for the next build"
fi
find "$LIVE/.lake/config" -name '*.olean' -delete
touch "$CASE_DIR/dep.hold"
previous=$PWD
cd "$LIVE"
rbuild_bg -- depData
cd "$previous"
held=$RB_PID held_out=$RB_OUT
poll 120 test -e "$CASE_DIR/dep.held" || { cat "$held_out"; fail "$CASE: the load did not reach its hold"; }
git -C "$dep" checkout -q --detach "$rev2"
rm "$CASE_DIR/dep.hold"
touch "$CASE_DIR/dep.go"
await_client "$held" 120
cat "$held_out"
[ "$RB_EXIT" = 0 ] || fail "$CASE: the held build exited $RB_EXIT"
expect_resident "$held"
build_in "$LIVE" depData
want_exit 0
[ "$(git -C "$dep" rev-parse HEAD)" = "$rev1" ] && [ "$(cat "$LIVE/dep-data.txt")" = one ] ||
  fail "$CASE: the build after a checkout in a dependency during the load left it at the checked-out revision"

new_case drainHoldClient
unset LAKE_RESIDENT_WATCH_DRAIN_HOLD
# The drain's hold (LAKE_RESIDENT_WATCH_DRAIN_HOLD, which the key leaves out) is that of the environment of the build
# that ran last in the process: in a process that a build without it started, after a build with it, no drain names an
# edit made while its file exists until the file is gone; after a later build without it, a drain names an edit at once.
drain_hold=$CASE_DIR/drain.hold
# drain_build [NAME=VALUE ...]: a build of P in the process of LIVE (LIVE_BUILDER), with the given environment
drain_build() {
  local previous=$PWD
  cd "$LIVE"
  rbuild_bg "$@" -- P
  await_client "$RB_PID" 120
  cd "$previous"
  cat "$RB_OUT"
  [ "$RB_EXIT" = 0 ] || fail "$CASE: client $RB_PID exited $RB_EXIT"
  if resident_on; then
    [ "$(builder_of "$RB_PID")" = "$LIVE_BUILDER" ] || fail "$CASE: client $RB_PID built in another process"
  fi
}
# a_named: `lake resident status` in LIVE names P/A.lean
a_named() {
  rstatus "$LIVE"
  grep -q '^named .*/P/A\.lean$' <<<"$ST_OUT"
}
# edit_a VALUE: P/A.lean, edited to give A.value VALUE, once a drain that passed its hold check before has ended
edit_a() {
  sleep 1
  printf 'module\n\n/-! A changed leaf value. -/\n\npublic section\n\ndef A.value : Nat := %s\n' "$1" > "$LIVE/P/A.lean"
}
prime P
drain_build "LAKE_RESIDENT_WATCH_DRAIN_HOLD=$drain_hold"
wait_watch_on "$LIVE"
touch "$drain_hold"
edit_a 2
if resident_on; then
  # Three of the timer's drains
  sleep 1.5
  ! a_named || fail "$CASE: a drain read an edit while the drain hold of the last build's environment existed"
  rm "$drain_hold"
  poll 5 a_named || fail "$CASE: no drain named the edit once the drain hold was gone"
else
  rm "$drain_hold"
fi
drain_build
wait_watch_on "$LIVE"
touch "$drain_hold"
edit_a 3
if resident_on; then
  poll 5 a_named || fail "$CASE: the drain hold of an earlier build's environment held the drain"
fi
rm "$drain_hold"

new_case serviceLog
export LAKE_RESIDENT_WATCH=0
SERVICE=1
SYSROOT=$("$LAKE" env printenv LEAN_SYSROOT)
prime P
# Truncating the file does not change any environment variable or workspace input.
# The copy gets this same empty log and the same pre-build CAS contents.
: > "$LIVE/remote.jsonl"
compare_build 0 P

new_case statusZero
export LAKE_RESIDENT_WATCH=0
# Once the process has freed what a build held, after that build's `exit` frame, it holds no job and no store of its
# builds. While a build holds a finished module at its barrier, status answers at once with both counts above 0; once
# that build has ended and the process's record reads idle again, it answers 0.
prime P
status_zero "$LIVE"
build_in "$LIVE" P
want_exit 0
if resident_on; then
  [ "$(builder_of "$RB_PID")" = "$LIVE_BUILDER" ] || fail "$CASE: the second build ran in another process"
fi
status_zero "$LIVE"
start_held "$LIVE"
status_held "$LIVE"
release_held "$LIVE"
if resident_on; then
  [ "$(builder_of "$HELD_PID")" = "$LIVE_BUILDER" ] || fail "$CASE: the held build ran in another process"
fi
status_zero "$LIVE"

new_case statusReadOnly
export LAKE_RESIDENT_WATCH=0
# Status is read-only. While a build waits at its barrier, repeated queries, one with other build-only values in its
# environment, answer without the build's turn, write no line to the client log, and neither restart nor re-key the
# process. Queries between builds do not postpone the idle exit.
IDLE=5
export LAKE_RESIDENT_IDLE=$IDLE
prime P
if resident_on; then
  id=$(resident_id_of "$LIVE_BUILDER") || fail "$CASE: no record names the builder $LIVE_BUILDER"
  key=$(jq -r '.keyHash' "$LAKE_RESIDENT_DIR/$id.json")
fi
start_held "$LIVE"
mark=$(log_mark)
for _ in 1 2 3; do status_held "$LIVE"; done
status_held "$LIVE" "LAKE_REMOTE_EXEC_LOG=$CASE_DIR/other.jsonl" RESIDENT_REUSE_OTHER=1
[ "$(log_mark)" = "$mark" ] || held_fail "$LIVE" "$CASE: a status query wrote to the client log"
release_held "$LIVE"
if resident_on; then
  [ "$(builder_of "$HELD_PID")" = "$LIVE_BUILDER" ] || fail "$CASE: the held build ran in another process"
  [ "$(rfield "$HELD_PID" newProcess)" = false ] || fail "$CASE: the held build started a process"
  test_exp "$(resident_pids)" = "$LIVE_BUILDER"
  test_exp "$(jq -r '.keyHash' "$LAKE_RESIDENT_DIR/$id.json")" = "$key"
  test_exp "$(pod_phase "$LAKE_RESIDENT_POD_DIR/pod/$id.json")" = admitted
  # The process exits once it has been idle for LAKE_RESIDENT_IDLE, whatever the queries
  t0=$(now_ms)
  gone=0
  while [ $(($(now_ms) - t0)) -lt $(((IDLE + 5) * 1000)) ]; do
    rstatus "$LIVE"
    if ! proc_alive "$LIVE_BUILDER"; then gone=1; break; fi
    sleep 0.1
  done
  elapsed=$(($(now_ms) - t0))
  [ "$gone" = 1 ] && [ "$elapsed" -le $(((IDLE + 3) * 1000)) ] ||
    fail "$CASE: with status queries, the process idle for $IDLE s still ran after $elapsed ms"
fi

resident_end
