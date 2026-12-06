#!/usr/bin/env bash
source ../common.sh
source ../resident-lib.sh

# The resident process's life: the rows of the plan's state table that name `residentLife`. Cases: `noShellHighFd`
# (no shell can close an inherited descriptor above 9: start-failed), `startTimeout` (no record within the start
# timeout: start-failed), `idleDefault` and `idleSetting` (the idle period), `twoAtOnce` (two clients of one workspace
# share one process), `killed`, `stopped` and `staleRecord` (a dead, stopped or stale process is replaced), `clientKilled`
# and `processKilled` (a death during a build), `starterKilled` (a reservation whose client died before its process
# was ready: a late process exits without loading, and after the reservation's deadline the next client retires the
# slot and proves the exit before it admits a new process), and `nested` (a build inside a resident build).

./clean.sh
mkdir -p work
export LAKE_RESIDENT_LOG=${LAKE_RESIDENT_LOG:-$PWD/work/produced.resident.log}
resident_setup
WORK=$RESIDENT_TEST_DIR/work
LAKE=$(realpath "$(command -v "$LAKE")")
export -n LAKE
export LAKE_FOR_NESTED=$LAKE
export LAKE_ARTIFACT_CACHE=false LAKE_NO_CACHE=true LAKE_RESIDENT_IDLE=60
export LAKE_RESIDENT_POD_MAX=2
unset LAKE_REMOTE_EXEC LAKE_REMOTE_CACHE LAKE_NO_BUILD_LOCK LAKE_RESIDENT_ENV_IGNORE

# fixtures/stat-{gvisor,runc}.txt were captured with cat /proc/$$/stat (the plan's command). resident-lib.sh reads a
# process's start time (field 22) with stat_start_time, for each checked signal and for the cleanup.
echo 'fixtures: the start time of /proc/<pid>/stat'
test_exp "$(stat_start_time < "$RESIDENT_TEST_DIR/fixtures/stat-gvisor.txt")" = 1021421
test_exp "$(stat_start_time < "$RESIDENT_TEST_DIR/fixtures/stat-runc.txt")" = 505487
# staleRecord changes a real record's startTime; it must never signal a pid with another startTime.

declare -A CLIENT_OUTPUTS=()
EXTRA_PIDS=()
GATES=()
life_cleanup() {
  local rc=$? p gate
  set +e
  for gate in "${GATES[@]}"; do touch "$gate"; done
  for p in "${!CLIENT_OUTPUTS[@]}" "${EXTRA_PIDS[@]}"; do kill -KILL "$p" 2>/dev/null; done
  # Preserve the script's status for the shared trap, which stops every resident in our directory.
  (exit "$rc")
  resident_cleanup
}
trap life_cleanup EXIT

poll() {
  local seconds=$1; shift
  local i
  for i in $(seq $((seconds * 10))); do
    if "$@"; then return 0; fi
    sleep 0.1
  done
  return 1
}
not_running() { ! kill -0 "$1" 2>/dev/null; }
start_build() {
  rbuild_bg "$@"
  CLIENT_OUTPUTS[$RB_PID]=$RB_OUT
}
collect() {
  local pid=$1
  if ! poll 120 not_running "$pid"; then
    kill -KILL "$pid" 2>/dev/null || true
    fail "client $pid exceeded 120 s"
  fi
  rwait "$pid"
  RB_PID=$pid
  RB_OUT=${CLIENT_OUTPUTS[$pid]}
  unset "CLIENT_OUTPUTS[$pid]"
}
build() { start_build "$@"; collect "$RB_PID"; }
want_exit() {
  if [ "$RB_EXIT" != "$1" ]; then cat "$RB_OUT"; fail "want exit $1, got $RB_EXIT"; fi
}
enter() {
  stop_residents
  echo "case $1"
  mkdir -p "$WORK/$1"
  cp "$RESIDENT_TEST_DIR/lakefile.lean" "$RESIDENT_TEST_DIR/P.lean" "$WORK/$1/"
  chmod -R u+w "$WORK/$1"
  cd "$WORK/$1"
  GATES+=("$PWD/go")
}
record_for() {
  local f
  for f in "$LAKE_RESIDENT_DIR"/*.json; do
    [ -f "$f" ] || continue
    if jq -e --arg root "$PWD" '.workspace == $root' "$f" >/dev/null; then
      printf '%s\n' "$f"
      return 0
    fi
  done
  return 1
}
active_builder() {
  local record
  record=$(record_for)
  jq -er 'select(.state == "building") | .pid' "$record"
}
# files_gone PREFIX: the record, lock and exit status of `<dir>/<id>` and the process's secret are gone
files_gone() {
  local ext
  for ext in json lock exit; do [ ! -e "$1.$ext" ] || return 1; done
  [ ! -e "$(resident_secret "${1##*/}")" ]
}
assert_new() {
  expect_resident "$RB_PID"
  test_exp "$(builder_of "$RB_PID")" != "$OLD_BUILDER"
  test_exp "$(rfield "$RB_PID" newProcess)" = true
}
# reserve_and_kill DELAY_MS: starts a build at one slot (LAKE_RESIDENT_POD_MAX=1) whose client's start timeout (2 s)
# sets its reservation's deadline and whose new process waits DELAY_MS before its first record; once the reservation
# (RESERVED_ID) and its process (RESERVED_PID, RESERVED_START) exist, kills the client
reserved_now() { RESERVED_ID=$(pod_reserved_id); }
reserved_proc() { RESERVED_PID=$(resident_serve_pid "$RESERVED_ID"); }
reserve_and_kill() {
  local starter
  start_build LAKE_RESIDENT_POD_MAX=1 LAKE_RESIDENT_START_TIMEOUT=2 "LAKE_RESIDENT_START_DELAY_MS=$1" -- P
  starter=$RB_PID
  test_cmd poll 10 reserved_now
  test_cmd poll 10 reserved_proc
  RESERVED_START=$(proc_start_time "$RESERVED_PID")
  kill -KILL "$starter"
  collect "$starter"
  want_exit 137
}

# none + a high inherited fd, with no shell capable of closing it: D4 start-failed.
enter noShellHighFd
exec 12> inherited-file
build LAKE_PUSH_SHELL="$PWD/no-such-shell" -- P
exec 12>&-
want_exit 0
expect_local "$RB_PID" start-failed
for pid in $(resident_pids); do wait_gone "$pid" 5; done

# starting + the timeout passes before the delayed process's first record (S1, D4).
enter startTimeout
build LAKE_RESIDENT_START_TIMEOUT=1 LAKE_RESIDENT_START_DELAY_MS=3000 -- P
want_exit 0
expect_local "$RB_PID" start-failed
for pid in $(resident_pids); do wait_gone "$pid" 5; done

# S2: the default is 30 minutes, and S8's pod maximum is 1, independently of harness settings.
# Reading config tests the default without a thirty-minute sleep.
echo 'case idleDefault'
env -u LAKE_RESIDENT_IDLE -u LAKE_RESIDENT_POD_MAX timeout 30 "$LAKE" resident config > "$WORK/default.config"
grep -Fx 'LAKE_RESIDENT_IDLE=1800 (default)' "$WORK/default.config"
grep -Fx 'LAKE_RESIDENT_POD_MAX=1 (default)' "$WORK/default.config"

# Even in the process-off run the setting's ordinary build must succeed and log reason off.
enter idleSetting
if [ "$RESIDENT_OFF" = 1 ]; then
  build LAKE_RESIDENT_IDLE=2 -- P
  want_exit 0
  expect_resident "$RB_PID"
else
  LAKE_RESIDENT_IDLE=2 timeout 30 "$LAKE" resident config > idle.config
  grep -Fx 'LAKE_RESIDENT_IDLE=2 (environment)' idle.config
  start_build LAKE_RESIDENT_IDLE=2 -- hold
  client=$RB_PID
  test_cmd poll 60 test -f started
  pid=$(active_builder)
  # More than the idle setting passes during a build; it must not count as idle time.
  sleep 2.2
  test_cmd kill -0 "$pid"
  touch go
  collect "$client"
  want_exit 0
  expect_resident "$client"
  test_exp "$(builder_of "$client")" = "$pid"
  sleep 1
  test_cmd kill -0 "$pid"
  wait_gone "$pid" 5
fi

if [ "$RESIDENT_OFF" = 0 ]; then
  # none/starting/building + a second client: one process, one waiting line, serialized builds.
  enter twoAtOnce
  start_build LAKE_RESIDENT_START_DELAY_MS=300 -- hold
  client_a=$RB_PID; out_a=$RB_OUT
  start_build LAKE_RESIDENT_START_DELAY_MS=300 -- hold
  client_b=$RB_PID; out_b=$RB_OUT
  test_cmd poll 60 test -f started
  expected_wait="waiting for another Lake process building this workspace to finish (lock: $PWD/.lake/build.lock)"
  waiting() { grep -Fqx "$expected_wait" "$out_a" "$out_b"; }
  test_cmd poll 10 waiting
  records=0
  for record in "$LAKE_RESIDENT_DIR"/*.json; do
    [ -f "$record" ] || continue
    if jq -e --arg root "$PWD" '.workspace == $root' "$record" >/dev/null; then records=$((records + 1)); fi
  done
  test_exp "$records" = 1
  touch go
  collect "$client_a"; want_exit 0
  collect "$client_b"; want_exit 0
  expect_resident "$client_a"
  expect_resident "$client_b"
  test_exp "$(builder_of "$client_a")" = "$(builder_of "$client_b")"
  test_exp "$(grep -Fhx "$expected_wait" "$out_a" "$out_b" | wc -l)" -eq 1
  starts=0
  for client in "$client_a" "$client_b"; do
    if [ "$(rfield "$client" newProcess)" = true ]; then starts=$((starts + 1)); fi
  done
  test_exp "$starts" = 1

  # idle + SIGKILL: remove the dead process's record, cookie, lock and exit status; restart.
  enter killed
  build -- P; want_exit 0; expect_resident "$RB_PID"
  OLD_BUILDER=$(builder_of "$RB_PID")
  record=$(record_for); old_prefix=${record%.json}
  kill -KILL "$OLD_BUILDER"
  wait_gone "$OLD_BUILDER" 5
  test_cmd poll 5 test -f "$old_prefix.exit"
  build -- P; want_exit 0
  assert_new
  test_cmd poll 5 files_gone "$old_prefix"

  # idle + SIGSTOP: the 5 s welcome deadline must end in SIGKILL, cleanup and a new process.
  enter stopped
  build -- P; want_exit 0; expect_resident "$RB_PID"
  OLD_BUILDER=$(builder_of "$RB_PID")
  record=$(record_for); old_prefix=${record%.json}
  kill -STOP "$OLD_BUILDER"
  start_build -- P
  test_cmd poll 15 not_running "$RB_PID"
  collect "$RB_PID"; want_exit 0
  assert_new
  wait_gone "$OLD_BUILDER" 3
  test_cmd poll 5 files_gone "$old_prefix"

  # any + a stale record whose pid belongs to someone else: remove it, but do not signal that pid.
  enter staleRecord
  build -- P; want_exit 0; expect_resident "$RB_PID"
  OLD_BUILDER=$(builder_of "$RB_PID")
  record=$(record_for); old_prefix=${record%.json}
  kill -KILL "$OLD_BUILDER"
  wait_gone "$OLD_BUILDER" 5
  test_cmd poll 5 test -f "$old_prefix.exit"
  sleep 60 &
  sentinel=$!
  EXTRA_PIDS+=("$sentinel")
  jq --argjson pid "$sentinel" '.pid = $pid | .startTime = 0' "$record" > "$record.new"
  mv "$record.new" "$record"
  build -- P; want_exit 0
  assert_new
  test_cmd kill -0 "$sentinel"
  test_cmd poll 5 files_gone "$old_prefix"
  kill -KILL "$sentinel"
  test_cmd poll 5 not_running "$sentinel"
  rwait "$sentinel"
  EXTRA_PIDS=()

  # building + client killed: cancel jobs not yet started; drain the running compile with its lock.
  enter clientKilled
  mkdir P
  cat > P/Slow.lean <<EOF
module

/-! An in-flight compiler held at a bounded gate for the resident cancellation test, LINUX-2856. -/

public section

#eval show IO Unit from do
  IO.FS.writeFile "$PWD/compile-started" ""
  for _ in [0:1200] do
    if ← System.FilePath.pathExists "$PWD/go" then
      IO.FS.writeFile "$PWD/compile-finished" ""
      return
    IO.sleep 50
  throw (IO.userError "residentLife compile gate timed out")
def slowValue : Nat := 1
EOF
  cat > P/After.lean <<'EOF'
module
import P.Slow

/-! This compile must not start after its resident client's cancellation, LINUX-2856. -/

public section

def afterValue : Nat := slowValue
EOF
  cat > P.lean <<'EOF'
module
import P.After

/-! Orders the cancellation test's second compile after the gated one, LINUX-2856. -/
EOF
  start_build -- P
  client=$RB_PID
  test_cmd poll 60 test -f compile-started
  pid=$(active_builder)
  test_exp "$pid" != "$client"
  kill -KILL "$client"
  collect "$client"; want_exit 137
  test_cmd kill -0 "$pid"
  if flock -n .lake/build.lock true; then fail 'running compile lost the build lock'; fi
  start_build -- --no-build P
  next_client=$RB_PID; next_out=$RB_OUT
  test_cmd poll 10 grep -q 'waiting for another Lake process' "$next_out"
  test_exp ! -e .lake/build/lib/lean/P/After.olean
  test_exp ! -e compile-finished
  touch go
  collect "$next_client"; want_exit 3
  expect_resident "$next_client"
  test_exp "$(builder_of "$next_client")" = "$pid"
  test_exp -f compile-finished
  test_exp ! -e .lake/build/lib/lean/P/After.olean
  build -- P; want_exit 0; expect_resident "$RB_PID"
  test_exp "$(builder_of "$RB_PID")" = "$pid"

  # building + process killed: propagate the shell's SIGKILL status to the still-live client.
  enter processKilled
  start_build -- hold
  client=$RB_PID
  test_cmd poll 60 test -f started
  pid=$(active_builder)
  kill -KILL "$pid"
  collect "$client"; want_exit 137
  expect_resident "$client"
  test_exp "$(builder_of "$client")" = "$pid"
  test_exp "$(rfield "$client" exit)" = 137
  wait_gone "$pid" 5
fi

# reserved + the reserving client dies before its process is ready (S8). One slot, so a new admission needs the
# reservation's.
enter starterKilled
if [ "$RESIDENT_OFF" = 1 ]; then
  build LAKE_RESIDENT_POD_MAX=1 LAKE_RESIDENT_START_TIMEOUT=2 LAKE_RESIDENT_START_DELAY_MS=6000 -- P
  want_exit 0
  expect_resident "$RB_PID"
else
  # The late starter: its process waits 6 s, past the reservation's deadline, so it validates the reservation and
  # exits by itself without loading the workspace (no lakefile or module is compiled)
  reserve_and_kill 6000
  old_id=$RESERVED_ID old_pid=$RESERVED_PID
  wait_gone "$old_pid" 15
  test_exp -z "$(find . -name '*.olean')"
  test_exp -f "$LAKE_RESIDENT_POD_DIR/pod/$old_id.json"
  # After the deadline, the next client retires the slot, proves the exit and admits a new process
  build LAKE_RESIDENT_POD_MAX=1 -- P
  want_exit 0
  expect_resident "$RB_PID"
  test_exp "$(rfield "$RB_PID" newProcess)" = true
  new_id=$(resident_id_of "$(builder_of "$RB_PID")") || fail "no record names the new process $(builder_of "$RB_PID")"
  test_exp "$new_id" != "$old_id"
  test_exp ! -e "$LAKE_RESIDENT_POD_DIR/pod/$old_id.json"
  test_cmd poll 5 files_gone "$LAKE_RESIDENT_DIR/$old_id"

  # The reaper: the next client comes after the deadline, while the process still waits before its first record; it
  # stops the checked startup group, and admits a new process only after its exit
  stop_residents
  reserve_and_kill 60000
  old_id=$RESERVED_ID old_pid=$RESERVED_PID old_start=$RESERVED_START
  sleep 2.5
  resident_watch_start
  build LAKE_RESIDENT_POD_MAX=1 -- P
  resident_watch_stop
  want_exit 0
  expect_resident "$RB_PID"
  test_exp "$(rfield "$RB_PID" newProcess)" = true
  test_exp "$(builder_of "$RB_PID")" != "$old_pid"
  if proc_alive "$old_pid" "$old_start"; then fail "the reservation's process $old_pid still runs after a new admission"; fi
  test_exp ! -e "$LAKE_RESIDENT_POD_DIR/pod/$old_id.json"
  test_cmd poll 5 files_gone "$LAKE_RESIDENT_DIR/$old_id"
fi

# any + a build inside the resident's target: local, never queue behind its own caller (S1, D4).
# This case also runs locally with the process off, where both lines must say reason off.
enter nested
mkdir nested
printf 'name = "nested"\n[[lean_lib]]\nname = "P"\n' > nested/lakefile.toml
cp P.lean nested/P.lean
build -- nested
want_exit 0
expect_resident "$RB_PID"
nested_client=$(cat nested-client)
expect_local "$nested_client" inside-resident
test_exp "$(rfield "$nested_client" exit)" = 0

resident_end
