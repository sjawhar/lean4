#!/usr/bin/env bash
# RESIDENT_LIFE_CASES selects idleDefault, idleSetting, idleOrigin, idleHeldKeep, idleSlowRead, idleSecondBuild,
# idleWaitingClient, idleSilentSocket, orphanSilentSocket, orphanWaitingClient, failedDuringBuild, stoppedFreeing,
# stoppedBuilding, stoppedPastWait, recordGoneBuilding, buildCap and buildCapKeep. Without it, the full suite runs.
if [ "$(wc -w <<<"${RESIDENT_LIFE_CASES:-}")" -gt 1 ]; then
  failed=()
  for c in $RESIDENT_LIFE_CASES; do
    rc=0
    RESIDENT_LIFE_CASES=$c ./test.sh || rc=$?
    echo "residentLife case $c: exit $rc"
    if [ "$rc" != 0 ]; then failed+=("$c"); fi
  done
  [ "${#failed[@]}" = 0 ] || { echo "residentLife failed cases: ${failed[*]}"; exit 1; }
  exit 0
fi

source ../common.sh
source ../resident-lib.sh

# The resident process's life. Cases: `noShellHighFd` (no shell can close an inherited descriptor above 9:
# start-failed), `startTimeout` (no record within the start timeout: start-failed), `idleDefault` and `idleSetting` (the
# idle period), `twoAtOnce` (two clients of one workspace share one process), `killed`, `stopped` and `staleRecord` (a
# dead, stopped idle or stale process is replaced), `stoppedFreeing` (a process stopped while it frees what a build held,
# after that build ended for its client: the next client waits a bounded time, then builds in its own process and
# leaves the process alive), `stoppedBuilding` and `recordGoneBuilding` (a process held in a build that answers no
# `hello`, or whose record is gone, keeps that build while another client waits for its exit), `stoppedPastWait` (a
# process held in a build and stopped past another client's wait for its exit: that client builds in its own process
# and prints the line of a fresh Lake that waits for the build lock once),
# `clientKilled` and `processKilled` (a death during a build), `failedDuringBuild` (a failure of `serve` during a build,
# `LAKE_RESIDENT_FAIL_ACCEPT`: its client still gets its answer, and the idle deadline or `SIGTERM` with the client gone
# still ends the process),
# `starterKilled` (a reservation whose client died before its process was ready: a late process exits without loading,
# and after the reservation's deadline the next client retires the slot and proves the exit before it admits a new
# process), `nested` (a build inside a resident build), the build cap (`LAKE_RESIDENT_MAX_BUILDS`, at 3 in its cases):
# - `buildCap`: the status read before the third build gives `builds=2 buildCap=3`, as the idle record does; after the
#   third build's keep the process exits and logs its decision with `reason: cap`; the fourth build starts a new process
#   and rebuilds no module.
# - `buildCapKeep`: with the third build's keep held at `publish`, the status gives `builds=3 buildCap=3`, the process
#   runs on, and once the hold ends the keep publishes and the process exits. With the background check held, a client
#   that arrives while that keep is held stops it (it publishes nothing), prints no waiting line and builds in a new
#   process; a client that arrives during the third build itself also builds in a new process, also where the process
#   gets a SIGTERM after the third build's client has left and before that client has the process's answer.
# and the SHA-256 of the Lake build's files, which a process computes from the end of its first build, while it is
# idle (read with `lake resident status --hash`):
# - `hashWaiterDies`: a client that dies while it waits for the turn holds the hash only until its handler has taken
#   the turn and that build has ended; the hash then goes on.
# - `hashDuringBuild`: the hash reads `waiting pieces=0` during the first build; once that build ends, with a second
#   build queued behind it, `paused pieces=0`, and the same 1 s later while that build waits at a barrier; and it goes
#   on once the process is idle again.
# - `hashPending`: the record writes of a first build and of a second build queued behind it give no `sha256`, the hash
#   reading `paused pieces=0` between them; once the hash reads `done`, the record gives each file's digest as
#   `sha256sum` gives it.
# - `hashIdentity`: the guard (`Guard.lean`) gives no digest of a file replaced before or during the hash; in a
#   toolchain copy whose Lake file is replaced during the first build, and in a second process while its hash runs, no
#   record write gives a digest of the replaced file, and the process exits.
# - `hashAbsent`: with an hour's sleep after each piece, the records of a first build and of two back-to-back builds
#   give no `sha256`, and a SIGTERM while the hash is pending ends the process with its record removed.

./clean.sh

# The process and its record are read from Linux's /proc
if [ "$UNAME" != Linux ]; then
  echo "Skipping test: the resident Lake process is read through Linux's /proc"
  exit 0
fi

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

# fixtures/stat-{gvisor,runc}.txt were captured with cat /proc/$$/stat. resident-lib.sh reads a process's start time
# (field 22) with stat_start_time, for each checked signal and for the cleanup.
echo 'fixtures: the start time of /proc/<pid>/stat'
test_exp "$(stat_start_time < "$RESIDENT_TEST_DIR/fixtures/stat-gvisor.txt")" = 1021421
test_exp "$(stat_start_time < "$RESIDENT_TEST_DIR/fixtures/stat-runc.txt")" = 505487
# staleRecord changes a real record's startTime; it must never signal a pid with another startTime.

EXTRA_PIDS=()
GATES=()
# LIFE_EVIDENCE: a function that prints the running case's evidence where the test fails, before the cleanup ends the
# case's builds; empty where the case has none
LIFE_EVIDENCE=
declare -A LIFE_HELPERS=()
life_cleanup() {
  local rc=$? p gate
  set +e
  if [ "$rc" != 0 ]; then
    resident_capture
    if [ -n "$LIFE_EVIDENCE" ]; then "$LIFE_EVIDENCE"; fi
  fi
  for gate in "${GATES[@]}"; do touch "$gate"; done
  if [ -n "${LIFE_OBSERVER_PID:-}" ]; then
    resident_signal TERM "$LIFE_OBSERVER_PID" "$LIFE_OBSERVER_START"
  fi
  for p in "${!LIFE_HELPERS[@]}"; do resident_signal TERM "$p" "${LIFE_HELPERS[$p]}"; done
  for p in "${!CLIENT_OUTPUTS[@]}" "${EXTRA_PIDS[@]}"; do kill -KILL "$p" 2>/dev/null; done
  # Preserve the script's status for the shared trap, which stops every resident in our directory.
  (exit "$rc")
  resident_cleanup
}
trap life_cleanup EXIT

enter() {
  stop_residents
  echo "case $1"
  mkdir -p "$WORK/$1"
  cp "$RESIDENT_TEST_DIR/lakefile.lean" "$RESIDENT_TEST_DIR/P.lean" "$WORK/$1/"
  chmod -R u+w "$WORK/$1"
  cd "$WORK/$1"
  GATES+=("$PWD/go")
  RESIDENT_CAPTURE_LOGS=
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
# no_sha256 RECORD: the record gives no `sha256`, empty or not, for any file of its Lake build
no_sha256() {
  jq -e 'all(.lakeBuild[]; has("sha256") | not)' "$1" >/dev/null ||
    fail "a record written while the hash is pending gives a SHA-256: $(cat "$1")"
}
# hash_past N: `hash_status` reads more than N pieces, the hash running or done
hash_past() {
  hash_status
  [ "$HASH_PIECES" -gt "$1" ] && { [ "$HASH_STATE" = running ] || [ "$HASH_STATE" = done ]; }
}
# hash_reading: `hash_status` reads `running` with at least one piece read
hash_reading() { hash_past 0 && [ "$HASH_STATE" = running ]; }
# toolchain_copy DIR: DIR becomes a toolchain that holds a copy of this test's Lake beside Lean, as remoteExec/test.sh's
# `toolchain` makes it. Its `bin/lake` is a copy, never a hard link: a link moves the change time of the test runner's
# own `lake`, and each resident process of each test that runs it then ends. The helper fails where that file, read
# before it changes anything, is not the same after the copy.
toolchain_copy() {
  local sysroot f id='device %d, inode %i, links %h, changed %z' before after
  before=$(stat -L -c "$id" -- "$LAKE")
  sysroot=$(lean --print-prefix)
  mkdir -p "$1/bin"
  for f in "$sysroot"/*; do [ "${f##*/}" = bin ] || ln -s "$f" "$1/"; done
  for f in "$sysroot"/bin/*; do [ "${f##*/}" = lake ] || ln -s "$f" "$1/bin/"; done
  cp "$LAKE" "$1/bin/lake"
  after=$(stat -L -c "$id" -- "$LAKE")
  [ "$after" = "$before" ] || fail "toolchain_copy changed $LAKE, the test runner's own lake: before: $before; after: $after"
}
# replace_identity FILE: FILE becomes a copy of itself: the same bytes, another identity
replace_identity() { cp "$1" "$1.new"; mv "$1.new" "$1"; }
# no_digest_until_gone PID RECORD FILE: until process PID exits, at most 10 s, no version of its record gives a `sha256`
# for FILE
no_digest_until_gone() {
  local deadline=$(($(now_ms) + 10000))
  while [ "$(now_ms)" -lt "$deadline" ]; do
    kill -0 "$1" 2>/dev/null || return 0
    if jq -e --arg f "$3" 'any(.lakeBuild[]; .path == $f and has("sha256"))' "$2" >/dev/null 2>&1; then
      fail "process $1's record gives a SHA-256 of $3, which was replaced: $(cat "$2")"
    fi
    sleep 0.02
  done
  fail "process $1 still runs 10 s after its Lake file $3 was replaced"
}

life_guard() (
  cd "$WORK"
  exec "$LAKE" env lean --run "$RESIDENT_TEST_DIR/Guard.lean" "$@"
)

life_observer_ready() {
  proc_alive "$LIFE_OBSERVER_PID" "$LIFE_OBSERVER_START" &&
    [ -e "$LIFE_OBSERVER_GATE.ready" ]
}
start_life_observer() {
  LIFE_OBSERVER_GATE=$PWD/${6:-observe}.go
  LIFE_OBSERVER_OUT=$PWD/${6:-observe}.observations
  local record client_start
  record=$(resident_record "$1")
  client_start=$(proc_start_time "$3")
  (
    cd "$WORK"
    exec timeout 90 "$LAKE" env lean --run "$RESIDENT_TEST_DIR/Guard.lean" \
      --observe "$1" "$2" "$record" "$LIFE_OBSERVER_GATE" "$LIFE_DECISIONS" "$3" "$client_start" "$4" "$5"
  ) > "$LIFE_OBSERVER_OUT" 2>&1 &
  LIFE_OBSERVER_PID=$!
  LIFE_OBSERVER_START=$(proc_start_time "$LIFE_OBSERVER_PID")
  poll 60 life_observer_ready ||
    { cat "$LIFE_OBSERVER_OUT"; fail "the lifetime observer did not become ready"; }
}
open_life_observer() {
  touch "$LIFE_OBSERVER_GATE"
  test_cmd poll 5 test -s "$LIFE_OBSERVER_GATE.started"
}
capture_life_origin() {
  poll 2 test -s "$LIFE_OBSERVER_GATE.origin" ||
    { cat "$LIFE_OBSERVER_OUT"; fail "the completed build did not publish its origin during cleanup"; }
  LIFE_ORIGIN=$(cat "$LIFE_OBSERVER_GATE.origin")
  [[ $LIFE_ORIGIN =~ ^[0-9]+$ ]] || fail "the recorded origin is '$LIFE_ORIGIN'"
}
cancel_life_observer() {
  resident_signal TERM "$LIFE_OBSERVER_PID" "$LIFE_OBSERVER_START"
  wait "$LIFE_OBSERVER_PID" 2>/dev/null || true
  LIFE_OBSERVER_PID=
}
schedule_life_release() {
  (
    sleeper=
    trap 'if [ -n "$sleeper" ]; then kill "$sleeper" 2>/dev/null; fi; exit' TERM INT
    sleep 20 & sleeper=$!
    wait "$sleeper" || exit
    touch "$@"
  ) &
  LIFE_HELPERS[$!]=$(proc_start_time "$!")
}
finish_life_observer() {
  local rc=0
  wait "$LIFE_OBSERVER_PID" || rc=$?
  LIFE_OBSERVER_PID=
  cat "$LIFE_OBSERVER_OUT"
  [ "$rc" = 0 ] || fail "the lifetime observer exited $rc"
}

idle_setup() {
  enter "$1"
  printf 'MemTotal:        8388608 kB\nAnonPages:            0 kB\n' > meminfo
  printf '8589934592\n' > memlimit
  LIFE_DECISIONS=$PWD/idle-decisions.jsonl
  RESIDENT_CAPTURE_LOGS=$LIFE_DECISIONS
  IDLE_ENVS=("LAKE_RESIDENT_IDLE=$2" "LAKE_RESIDENT_IDLE_LOG=$LIFE_DECISIONS" "LAKE_RESIDENT_WATCH=$3"
    "LAKE_RESIDENT_MEMINFO=$PWD/meminfo" "LAKE_RESIDENT_MEMLIMIT=$PWD/memlimit"
    "LAKE_RESIDENT_MEMINFO_DELAY_MS=${4:-0}" LAKE_RESIDENT_START_TIMEOUT=35)
}

# watch_turns_on: waits, for at most 60 s, until `watch_value` reads `on`; fails where it reads `off` or `unavailable`.
# The read that gives `on` is its last: a build started next reaches the process with no further status read spending
# the process's idle period
watch_turns_on() {
  local deadline v
  deadline=$(($(now_ms) + 60000))
  while :; do
    v=$(watch_value)
    case $v in
      on) return 0 ;;
      off | unavailable) fail "the watch reads $v, not on" ;;
    esac
    [ "$(now_ms)" -lt "$deadline" ] || fail "lake resident status does not read watch=on within 60 s: watch=$v"
    sleep 0.2
  done
}

# With the watch on, another client's stop cannot release this keep.
held_cleanup() {
  idle_setup "$1" "$2" 1
  GATES+=("$PWD/keep.go")
  IDLE_ENVS+=("LAKE_RESIDENT_WATCH_HOLD_KEEP=modules:$PWD/keep.go")
  touch keep.go
  build "${IDLE_ENVS[@]}" -- P
  want_exit 0
  expect_resident "$RB_PID"
  CLEANUP_PID=$(builder_of "$RB_PID")
  CLEANUP_START=$(proc_start_time "$CLEANUP_PID")
  watch_turns_on
  test_cmd proc_alive "$CLEANUP_PID" "$CLEANUP_START"
  rm keep.go
  start_build "${IDLE_ENVS[@]}" -- P hold
  CLEANUP_CLIENT=$RB_PID
  test_cmd poll 60 test -f started
  test_exp "$(active_builder)" = "$CLEANUP_PID"
  test_cmd proc_alive "$CLEANUP_PID" "$CLEANUP_START"
  CLEANUP_RECORD=$(resident_record "$CLEANUP_PID")
}
finish_cleanup_build() {
  touch go
  collect "$CLEANUP_CLIENT"
  want_exit 0
  expect_resident "$CLEANUP_CLIENT"
  test_exp "$(builder_of "$CLEANUP_CLIENT")" = "$CLEANUP_PID"
}

case_idleOrigin() {
  resident_on || return 0
  held_cleanup idleOrigin 20
  finish_cleanup_build
  test_cmd proc_alive "$CLEANUP_PID" "$CLEANUP_START"
  test_cmd jq -e '.state == "building"' "$CLEANUP_RECORD"
  before=$(life_guard --clock)
  [[ $before =~ ^[0-9]+$ ]] || fail "the monotonic clock printed '$before'"
  printf '%s\n' "$before" > before-release.ms
  sleep 0.2
  test_cmd proc_alive "$CLEANUP_PID" "$CLEANUP_START"
  touch keep.go
  wait_idle "$CLEANUP_PID"
  cp "$CLEANUP_RECORD" idle.record
  jq -e --argjson before "$before" '.idleSince > 0 and .idleSince <= $before' idle.record >/dev/null ||
    fail "idleSince was reset after cleanup: pre-release monoMs=$before record=$(cat idle.record)"
}

case_idleHeldKeep() {
  resident_on || return 0
  held_cleanup idleHeldKeep 3
  # The observer allows the gone read to end up to 4 s past the 3 s idle period
  start_life_observer "$CLEANUP_PID" "$CLEANUP_START" "$CLEANUP_CLIENT" 3000 7000
  open_life_observer
  finish_cleanup_build
  schedule_life_release "$PWD/keep.go"
  capture_life_origin
  test_cmd jq -e --argjson origin "$LIFE_ORIGIN" \
    '.state == "building" and .idleSince == $origin' "$LIFE_OBSERVER_GATE.record"
  test_exp ! -e keep.go
  finish_life_observer
  life_guard --until "$LIFE_ORIGIN" 7001 > keep-held-through.ms
  test_exp ! -e keep.go
  touch keep.go
  test_exp ! -e "$CLEANUP_RECORD"
  if proc_alive "$CLEANUP_PID" "$CLEANUP_START"; then
    fail "the completed build's held cleanup extended its idle lifetime"
  fi
}

life_memory_status() {
  local out line
  out=$(timeout 5 "$LAKE" resident status) || fail "the held build's memory status did not answer"
  line=${out##*$'\n'}
  [[ $line =~ ^memoryReads=([0-9]+)\ memoryReadAtMs=([0-9]+)\ memoryReadMs=([0-9]+)$ ]] ||
    fail "status lacks the memory read fields: $out"
  LIFE_MEMORY_COUNT=${BASH_REMATCH[1]}
  LIFE_MEMORY_AT=${BASH_REMATCH[2]}
  LIFE_MEMORY_MS=${BASH_REMATCH[3]}
}
life_memory_advanced() {
  life_memory_status
  [ "$LIFE_MEMORY_COUNT" -gt "$1" ]
}
# A read that starts at the build's end and waits 6 s past its FIFO payload does not delay the idle exit; no read starts
# in 8 s of the held build, longer than a read's 6 s wait and the timer's 1 s between reads.
case_idleSlowRead() {
  resident_on || return 0
  local client pid start feeder payload_before earliest
  idle_setup idleSlowRead 3 0 6000
  start_build "${IDLE_ENVS[@]}" -- hold
  client=$RB_PID
  test_cmd poll 60 test -f started
  pid=$(active_builder)
  start=$(proc_start_time "$pid")
  start_life_observer "$pid" "$start" "$client" 3000 4000
  # The process's first read starts with it
  test_cmd poll 30 life_memory_advanced 0
  test_exp "$LIFE_MEMORY_MS" -ge 6000
  mkfifo meminfo.fifo
  mv meminfo.fifo meminfo
  life_guard --feed-memory "$PWD/meminfo" "$PWD/memory.started" > memory.feed.log 2>&1 &
  feeder=$!
  LIFE_HELPERS[$feeder]=$(proc_start_time "$feeder")
  poll 60 test -e memory.started.ready ||
    { cat memory.feed.log; fail "the FIFO memory feed did not start"; }
  if poll 8 test -s memory.started; then fail "a memory read started during the held build"; fi
  open_life_observer
  touch go
  poll 30 test -s memory.started ||
    { cat memory.feed.log; fail "no memory read started at the build's end"; }
  wait "$feeder" || { cat memory.feed.log; fail "the FIFO memory feed failed"; }
  unset "LIFE_HELPERS[$feeder]"
  printf 'MemTotal:        8388608 kB\nAnonPages:            0 kB\n' > meminfo.next
  mv meminfo.next meminfo
  payload_before=$(cat memory.started)
  earliest=$((payload_before + 6000))
  printf 'beforePayloadMs=%s earliestCompletionMs=%s\n' "$payload_before" "$earliest" > memory.pending
  collect "$client"; want_exit 0; expect_resident "$client"
  test_exp "$(builder_of "$client")" = "$pid"
  capture_life_origin
  test_exp "$payload_before" -ge "$LIFE_ORIGIN"
  test_exp "$((LIFE_ORIGIN + 4000))" -lt "$earliest"
  finish_life_observer
  test_cmd jq -e --argjson earliest "$earliest" \
    '.firstGoneAfterMs + 1 < $earliest' "$LIFE_OBSERVER_OUT"
  if proc_alive "$pid" "$start"; then fail "the pending memory read extended the idle lifetime"; fi
}

case_idleSecondBuild() {
  resident_on || return 0
  local first second second_start pid start old_origin
  idle_setup idleSecondBuild 3 0
  GATES+=("$PWD/turnstile.open")
  start_build "${IDLE_ENVS[@]}" -- turnstile
  first=$RB_PID
  test_cmd poll 60 test -f turnstile.waiting
  pid=$(active_builder)
  start=$(proc_start_time "$pid")
  start_life_observer "$pid" "$start" "$first" 3000 4000 first
  open_life_observer
  touch turnstile.open
  collect "$first"; want_exit 0; expect_resident "$first"
  test_exp "$(builder_of "$first")" = "$pid"
  capture_life_origin
  old_origin=$LIFE_ORIGIN
  cancel_life_observer
  start_build "${IDLE_ENVS[@]}" -- turnstile
  second=$RB_PID
  second_start=$(proc_start_time "$second")
  test_cmd poll 60 test -f turnstile.waiting
  test_exp "$(active_builder)" = "$pid"
  schedule_life_release "$PWD/turnstile.open"
  test_cmd life_guard --alive-until "$pid" "$start" "$old_origin" 4001
  test_cmd proc_alive "$second" "$second_start"
  test_exp ! -e turnstile.open
  start_life_observer "$pid" "$start" "$second" 3000 4000 second
  open_life_observer
  touch turnstile.open
  collect "$second"; want_exit 0; expect_resident "$second"
  test_exp "$(builder_of "$second")" = "$pid"
  test_exp "$(rfield "$second" newProcess)" = false
  capture_life_origin
  test_exp "$LIFE_ORIGIN" -gt "$old_origin"
  finish_life_observer
}

life_client_started() {
  jq -e --argjson client "$1" --argjson builder "$2" \
    'select(.phase == "start" and .clientPid == $client and .builderPid == $builder)' "$RLOG" >/dev/null
}
case_idleWaitingClient() {
  resident_on || return 0
  local next next_start old_origin
  held_cleanup idleWaitingClient 3
  GATES+=("$PWD/turnstile.open")
  start_life_observer "$CLEANUP_PID" "$CLEANUP_START" "$CLEANUP_CLIENT" 3000 4000 first
  open_life_observer
  finish_cleanup_build
  schedule_life_release "$PWD/keep.go" "$PWD/turnstile.open"
  capture_life_origin
  old_origin=$LIFE_ORIGIN
  cancel_life_observer
  start_build "${IDLE_ENVS[@]}" -- turnstile
  next=$RB_PID
  next_start=$(proc_start_time "$next")
  test_cmd poll 10 life_client_started "$next" "$CLEANUP_PID"
  test_exp ! -e turnstile.waiting
  test_cmd life_guard --alive-until "$CLEANUP_PID" "$CLEANUP_START" "$old_origin" 4001
  test_cmd proc_alive "$next" "$next_start"
  test_exp ! -e turnstile.waiting
  test_exp ! -e keep.go
  touch keep.go
  test_cmd poll 60 test -f turnstile.waiting
  test_exp "$(active_builder)" = "$CLEANUP_PID"
  test_cmd proc_alive "$CLEANUP_PID" "$CLEANUP_START"
  test_exp ! -e turnstile.open
  start_life_observer "$CLEANUP_PID" "$CLEANUP_START" "$next" 3000 4000 second
  open_life_observer
  touch turnstile.open
  collect "$next"; want_exit 0; expect_resident "$next"
  test_exp "$(builder_of "$next")" = "$CLEANUP_PID"
  test_exp "$(rfield "$next" newProcess)" = false
  capture_life_origin
  test_exp "$LIFE_ORIGIN" -gt "$old_origin"
  finish_life_observer
}

# A connection that sends no `hello` is no client: `greet` waits up to 10 s for one, past the 3 s expiry.
case_idleSilentSocket() {
  resident_on || return 0
  local client pid start port silent opened
  idle_setup idleSilentSocket 3 0
  start_build "${IDLE_ENVS[@]}" -- hold
  client=$RB_PID
  test_cmd poll 60 test -f started
  pid=$(active_builder)
  start=$(proc_start_time "$pid")
  port=$(jq -r '.port' "$(resident_record "$pid")")
  [[ $port =~ ^[0-9]+$ ]] || fail "the record of $pid gives no port: $port"
  start_life_observer "$pid" "$start" "$client" 3000 4000
  open_life_observer
  touch go
  collect "$client"; want_exit 0; expect_resident "$client"
  test_exp "$(builder_of "$client")" = "$pid"
  capture_life_origin
  "${PYTHON:-python3}" -c 'import socket, sys, time
s = socket.create_connection(("127.0.0.1", int(sys.argv[1])))
open(sys.argv[2], "w").write(str(time.monotonic_ns() // 1000000))
time.sleep(12)' "$port" "$PWD/silent.ready" > silent.log 2>&1 &
  silent=$!
  LIFE_HELPERS[$silent]=$(proc_start_time "$silent")
  poll 2 test -s silent.ready || { cat silent.log; fail "the silent connection did not open"; }
  # Python's `time.monotonic_ns` and the origin's `IO.monoMsNow` both read CLOCK_MONOTONIC. A connection opened
  # late could reach the process only after its decision at origin + 3001 ms, and so test nothing.
  opened=$(cat silent.ready)
  [[ $opened =~ ^[0-9]+$ ]] || fail "the silent connection's open time is '$opened'"
  (( opened < LIFE_ORIGIN + 2000 )) ||
    fail "the silent connection opened at $opened ms, less than 1 s before the expiry at $LIFE_ORIGIN + 3001 ms"
  finish_life_observer
  resident_signal TERM "$silent" "${LIFE_HELPERS[$silent]}"
  unset "LIFE_HELPERS[$silent]"
}

# A build whose client has gone ends at once on SIGTERM: a connection that sends no `hello` is no other client.
case_orphanSilentSocket() {
  resident_on || return 0
  local client pid start port silent
  enter orphanSilentSocket
  start_build -- hold
  client=$RB_PID
  test_cmd poll 60 test -f started
  pid=$(active_builder)
  start=$(proc_start_time "$pid")
  port=$(jq -r '.port' "$(resident_record "$pid")")
  [[ $port =~ ^[0-9]+$ ]] || fail "the record of $pid gives no port: $port"
  "${PYTHON:-python3}" -c 'import socket, sys, time
s = socket.create_connection(("127.0.0.1", int(sys.argv[1])))
open(sys.argv[2], "w").close()
time.sleep(12)' "$port" "$PWD/silent.ready" > silent.log 2>&1 &
  silent=$!
  LIFE_HELPERS[$silent]=$(proc_start_time "$silent")
  poll 2 test -e silent.ready || { cat silent.log; fail "the silent connection did not open"; }
  kill -TERM "$pid"
  # The process defers SIGTERM while its build's client is connected
  sleep 0.5
  test_cmd proc_alive "$pid" "$start"
  kill -KILL "$client"
  collect "$client"; want_exit 137
  test_cmd wait_gone "$pid" 2
  resident_signal TERM "$silent" "${LIFE_HELPERS[$silent]}"
  unset "LIFE_HELPERS[$silent]"
}

# A welcomed client that waits for the turn is another client: the orphaned build does not end the process on
# SIGTERM, and that client still gets its build.
case_orphanWaitingClient() {
  resident_on || return 0
  local client waiter waiter_out pid start
  enter orphanWaitingClient
  start_build -- hold
  client=$RB_PID
  test_cmd poll 60 test -f started
  pid=$(active_builder)
  start=$(proc_start_time "$pid")
  start_build -- P
  waiter=$RB_PID waiter_out=$RB_OUT
  test_cmd poll 10 grep -q 'waiting for another Lake process' "$waiter_out"
  kill -TERM "$pid"
  kill -KILL "$client"
  collect "$client"; want_exit 137
  sleep 0.5
  test_cmd proc_alive "$pid" "$start"
  touch go
  collect "$waiter"; want_exit 0; expect_resident "$waiter"
  test_exp "$(builder_of "$waiter")" = "$pid"
  test_cmd wait_gone "$pid" 5
}

# failed_setup PART IDLE: a process that a build with no LAKE_RESIDENT_FAIL_ACCEPT started (FAILED_PID, FAILED_START),
# with an idle period of IDLE s and its watch `on`, so that a stop cannot release the keep's hold; then a build of
# `hold` in that same process (FAILED_CLIENT) that sets LAKE_RESIDENT_FAIL_ACCEPT, during which `fail.go` and one
# status query make `acceptLoop` throw: the process decides `failed`, read from the setting after `applyRequest`, with
# one line
failed_setup() {
  idle_setup "failedDuringBuild-$1" "$2" 1
  GATES+=("$PWD/fail.go" "$PWD/keep.go")
  IDLE_ENVS+=("LAKE_RESIDENT_WATCH_HOLD_KEEP=modules:$PWD/keep.go")
  touch keep.go
  build "${IDLE_ENVS[@]}" -- P
  want_exit 0
  expect_resident "$RB_PID"
  FAILED_PID=$(builder_of "$RB_PID")
  FAILED_START=$(proc_start_time "$FAILED_PID")
  watch_turns_on
  rm keep.go
  start_build "${IDLE_ENVS[@]}" "LAKE_RESIDENT_FAIL_ACCEPT=$PWD/fail.go" -- hold
  FAILED_CLIENT=$RB_PID
  test_cmd poll 60 test -f started
  test_exp "$(active_builder)" = "$FAILED_PID"
  touch fail.go
  timeout 10 "$LAKE" resident status >/dev/null 2>&1 || true
  poll 10 decided "$LIFE_DECISIONS" "$FAILED_PID" ||
    fail "failedDuringBuild: process $FAILED_PID decided no exit within 10 s of a status query with fail.go"
  failed_one_line
  test_cmd proc_alive "$FAILED_PID" "$FAILED_START"
}
# failed_one_line: the idle log holds one decision of process FAILED_PID, `failed`
failed_one_line() {
  local got
  got=$(jq -c --argjson p "$FAILED_PID" 'select(.pid == $p) | .reason' "$LIFE_DECISIONS")
  [ "$got" = '"failed"' ] ||
    fail "failedDuringBuild: process $FAILED_PID must log one decision, failed; its reasons: $(tr '\n' ' ' <<<"$got")"
}

# A failure of `serve` during a build (LAKE_RESIDENT_FAIL_ACCEPT) decides `failed`, which waits for its clients'
# answers: the build's client still gets exit 0, and the idle log holds that one decision. That decision keeps both
# backstops of the build: with the keep held after the `exit` frame, the idle deadline still ends the process; and in a
# second process, `SIGTERM` with the build's client gone ends it while its `hold` job still runs.
case_failedDuringBuild() {
  resident_on || return 0
  failed_setup idle 5
  touch go
  collect "$FAILED_CLIENT"
  want_exit 0
  expect_resident "$FAILED_CLIENT"
  test_exp "$(builder_of "$FAILED_CLIENT")" = "$FAILED_PID"
  poll 10 not_running "$FAILED_PID" ||
    fail "failedDuringBuild: process $FAILED_PID, failed with its keep held, still ran 10 s after its build's end"
  test_exp ! -e keep.go
  failed_one_line
  failed_setup orphaned 60
  kill -TERM "$FAILED_PID"
  sleep 0.5
  test_cmd proc_alive "$FAILED_PID" "$FAILED_START"
  kill -KILL "$FAILED_CLIENT"
  collect "$FAILED_CLIENT"; want_exit 137
  poll 5 not_running "$FAILED_PID" ||
    fail "failedDuringBuild: process $FAILED_PID, failed, still ran 5 s after SIGTERM and its build's client went"
  test_exp ! -e go
  failed_one_line
}

# A process stopped while it frees what a build held, after that build has ended for its client: its record says
# `building`, its keep is held at `publish` and the workspace's build lock is free. A second client's `hello` gets no
# answer within 5 s, so that client retires it with no signal; it waits a bounded time (30 s) for its exit, then builds
# in its own process (`reason: exit-timeout`), and the stopped process still runs.
case_stoppedFreeing() {
  resident_on || return 0
  local hold pid start record next
  enter stoppedFreeing
  GATES+=("$PWD/keep.go")
  hold="LAKE_RESIDENT_WATCH_HOLD_KEEP=publish:$PWD/keep.go"
  touch keep.go
  build "$hold" -- P; want_exit 0; expect_resident "$RB_PID"
  pid=$(builder_of "$RB_PID")
  start=$(proc_start_time "$pid")
  wait_watch_on
  rm keep.go
  build "$hold" -- P; want_exit 0; expect_resident "$RB_PID"
  test_exp "$(builder_of "$RB_PID")" = "$pid"
  record=$(resident_record "$pid") || fail "stoppedFreeing: no record names the process $pid"
  jq -e '.state == "building"' "$record" >/dev/null ||
    fail "stoppedFreeing: the record of a process whose keep is held does not say building: $(cat "$record")"
  if lock_held .lake/build.lock; then
    fail "stoppedFreeing: process $pid holds the build lock while it frees what its ended build held"
  fi
  kill -STOP "$pid"
  start_build "$hold" -- P
  next=$RB_PID
  poll 90 not_running "$next" ||
    fail "stoppedFreeing: the client of a stopped process whose record says building still runs after 90 s"
  collect "$next"; want_exit 0
  expect_local "$next" exit-timeout
  proc_alive "$pid" "$start" || fail "stoppedFreeing: the stopped process $pid, whose record says building, was ended"
  resident_signal CONT "$pid" "$start"
  touch keep.go
  test_cmd wait_gone "$pid" 30
}

# A process held in a build and stopped gives a second client's `hello` no answer within 5 s: that client retires it
# with no signal, so the build ends for its client once the process goes on. The second client prints the line of a
# fresh Lake that waits for the build lock, and builds in a new process.
case_stoppedBuilding() {
  resident_on || return 0
  local client pid start entry next next_out
  enter stoppedBuilding
  start_build -- hold
  client=$RB_PID
  test_cmd poll 60 test -f started
  pid=$(active_builder)
  start=$(proc_start_time "$pid")
  entry=$LAKE_RESIDENT_POD_DIR/pod/$(resident_id_of "$pid").json
  test_exp "$(pod_phase "$entry")" = admitted
  kill -STOP "$pid"
  start_build -- P
  next=$RB_PID next_out=$RB_OUT
  test_cmd poll 20 not_admitted "$entry"
  resident_signal CONT "$pid" "$start"
  touch go
  collect "$client"
  [ "$RB_EXIT" = 0 ] ||
    fail "stoppedBuilding: the build of a process that answered no hello ended with exit $RB_EXIT"
  expect_resident "$client"
  test_exp "$(builder_of "$client")" = "$pid"
  collect "$next"; want_exit 0; expect_resident "$next"; expect_new "$next" true
  test_exp "$(builder_of "$next")" != "$pid"
  match_text "waiting for another Lake process building this workspace to finish (lock: $PWD/.lake/build.lock)" \
    "$next_out"
}

# has_open PID FILE: process PID has FILE, a real path, open
has_open() {
  local fd
  for fd in "/proc/$1/fd/"*; do
    [ "$(readlink "$fd" 2>/dev/null)" != "$2" ] || return 0
  done
  return 1
}
# waits_for_lock PID FILE: process PID has FILE open at two looks 1 s apart. A client's probe of the build lock opens it
# only for a moment; the build in the client's own process holds it open while it waits for the lock
waits_for_lock() { has_open "$1" "$2" && sleep 1 && has_open "$1" "$2"; }

# A process held in a build and stopped past the 30 s that a second client waits for its exit: that client prints the
# line of a fresh Lake that waits for the build lock, then builds in its own process (`reason: exit-timeout`), whose
# wait for the lock that the stopped process holds prints no second line.
case_stoppedPastWait() {
  resident_on || return 0
  local client pid start entry next next_out lock lines
  enter stoppedPastWait
  start_build -- hold
  client=$RB_PID
  test_cmd poll 60 test -f started
  pid=$(active_builder)
  start=$(proc_start_time "$pid")
  entry=$LAKE_RESIDENT_POD_DIR/pod/$(resident_id_of "$pid").json
  test_exp "$(pod_phase "$entry")" = admitted
  lock=$(readlink -f .lake/build.lock)
  kill -STOP "$pid"
  start_build -- P
  next=$RB_PID next_out=$RB_OUT
  test_cmd poll 20 not_admitted "$entry"
  poll 90 waits_for_lock "$next" "$lock" ||
    fail "stoppedPastWait: client $next does not wait for the build lock in its own process within 90 s"
  resident_signal CONT "$pid" "$start"
  touch go
  collect "$client"
  [ "$RB_EXIT" = 0 ] || fail "stoppedPastWait: the build of the stopped process ended with exit $RB_EXIT"
  expect_resident "$client"
  test_exp "$(builder_of "$client")" = "$pid"
  collect "$next"; want_exit 0
  expect_local "$next" exit-timeout
  lines=$(grep -Fxc "waiting for another Lake process building this workspace to finish (lock: $PWD/.lake/build.lock)" \
    "$next_out" || true)
  [ "$lines" = 1 ] ||
    { cat "$next_out"; fail "stoppedPastWait: client $next printed the wait line $lines times, not once"; }
}

# A process held in a build whose private record is removed: a second client retires it with no signal and waits
# for its exit, and the build ends for its client once the test lets it go, 10 s later, past the client's 5 s wait
# and its two looks 500 ms apart. The second client then builds in a new process.
case_recordGoneBuilding() {
  resident_on || return 0
  local client pid start id entry next lost
  enter recordGoneBuilding
  start_build -- hold
  client=$RB_PID
  test_cmd poll 60 test -f started
  pid=$(active_builder)
  start=$(proc_start_time "$pid")
  id=$(resident_id_of "$pid")
  entry=$LAKE_RESIDENT_POD_DIR/pod/$id.json
  test_exp "$(pod_phase "$entry")" = admitted
  rm "$LAKE_RESIDENT_DIR/$id.json"
  start_build -- P
  next=$RB_PID
  test_cmd poll 20 not_admitted "$entry"
  sleep 10
  lost="recordGoneBuilding: the build of a process whose record is gone ended while another client waited"
  proc_alive "$pid" "$start" || fail "$lost"
  touch go
  collect "$client"
  [ "$RB_EXIT" = 0 ] || fail "$lost: exit $RB_EXIT"
  expect_resident "$client"
  test_exp "$(builder_of "$client")" = "$pid"
  collect "$next"; want_exit 0; expect_resident "$next"; expect_new "$next" true
  test_exp "$(builder_of "$next")" != "$pid"
}

# guard_refuses TEXT ARG...: `life_guard ARG...` exits 1 with a `FAIL:` line that holds TEXT; its output is printed
# indented
guard_refuses() {
  local text=$1 out rc=0 line refused=
  shift
  out=$(life_guard "$@" 2>&1) || rc=$?
  sed 's/^/  guard: /' <<<"$out"
  while IFS= read -r line; do
    if [[ $line == "FAIL: "*"$text"* ]]; then refused=1; fi
  done <<<"$out"
  [ "$rc" = 1 ] && [ -n "$refused" ] || fail "life_guard $* did not refuse with '$text' (exit $rc)"
}

case_idleDefault() {
  local line displayed actual
  echo 'case idleDefault'
  env -u LAKE_RESIDENT_IDLE -u LAKE_RESIDENT_POD_MAX timeout 30 "$LAKE" resident config > "$WORK/default.config"
  line=$(grep '^LAKE_RESIDENT_IDLE=' "$WORK/default.config")
  [[ $line =~ ^LAKE_RESIDENT_IDLE=([0-9]+)\ \(default\)$ ]] ||
    fail "the idle default lacks a numeric value or default source: $line"
  displayed=${BASH_REMATCH[1]}
  test_exp "$displayed" = 1799
  actual=$(unset LAKE_RESIDENT_IDLE LAKE_RESIDENT_POD_MAX; life_guard --default-idle)
  [[ $actual =~ ^[0-9]+$ ]] || fail "Settings.read printed '$actual', not idle seconds"
  test_exp "$displayed" = "$actual"
  grep -Fx 'LAKE_RESIDENT_POD_MAX=1 (default)' "$WORK/default.config"
  test_cmd life_guard --idle-decision
  # The observer's verdict on an exit decision, with no process, for a 3000 ms idle period from 1000 ms: a `sigterm`
  # exit 500 ms into it passes where the case allows `sigterm` and fails where it does not; a `sigterm` exit after it
  # fails where the case allows no other reason; an `idle` decision at its end passes
  printf '%s\n' \
    '{"pid":7,"startTime":1,"originMs":1000,"periodMs":3000,"decidedAtMs":1500,"reason":"sigterm"}' \
    '{"pid":8,"startTime":1,"originMs":1000,"periodMs":3000,"decidedAtMs":4500,"reason":"sigterm"}' \
    '{"pid":9,"startTime":1,"originMs":1000,"periodMs":3000,"decidedAtMs":4001,"reason":"idle"}' \
    > "$WORK/decisions.jsonl"
  test_cmd life_guard --decision "$WORK/decisions.jsonl" 7 1 1000 3000 1600 orphaned,sigterm
  guard_refuses 'is gone before the earliest full-period boundary' \
    --decision "$WORK/decisions.jsonl" 7 1 1000 3000 1600 memory
  guard_refuses 'exited for sigterm, which the case does not allow' --decision "$WORK/decisions.jsonl" 8 1 1000 3000 4600
  test_cmd life_guard --decision "$WORK/decisions.jsonl" 9 1 1000 3000 4002
}

# setting_running: a client of idleSetting that `collect` has not collected still runs
setting_running() {
  local p
  for p in "${!CLIENT_OUTPUTS[@]}"; do proc_alive "$p" && return 0; done
  return 1
}
# setting_evidence: idleSetting's evidence where it fails, after `resident_capture` and before the cleanup ends its
# builds: its turnstile opens until its clients have ended, for at most 10 s, so that each writes its end line; then
# the client log's lines of its workspace (start and end, with any `retired` note)
setting_evidence() {
  local dir=$WORK/idleSetting i
  for i in $(seq 100); do
    setting_running || break
    touch "$dir/turnstile.open"
    sleep 0.1
  done
  echo "idleSetting: the client log's lines of its workspace:"
  jq -c --arg ws "$(cd "$dir" && pwd -P)" 'select(.workspace == $ws)' "$RLOG"
}

case_idleSetting() {
  enter idleSetting
  if ! resident_on; then
    build LAKE_RESIDENT_IDLE=2 -- P
    want_exit 0
    expect_resident "$RB_PID"
    return
  fi
  LIFE_EVIDENCE=setting_evidence
  LIFE_DECISIONS=$PWD/idle-decisions.jsonl
  RESIDENT_CAPTURE_LOGS=$LIFE_DECISIONS
  LAKE_RESIDENT_IDLE=2 timeout 30 "$LAKE" resident config > idle.config
  grep -Fx 'LAKE_RESIDENT_IDLE=2 (environment)' idle.config
  GATES+=("$PWD/turnstile.open")
  start_build LAKE_RESIDENT_IDLE=2 LAKE_RESIDENT_IDLE_LOG="$LIFE_DECISIONS" -- turnstile
  first=$RB_PID
  test_cmd poll 60 test -f turnstile.waiting
  pid=$(active_builder) || fail "idleSetting: no process of this workspace builds the turnstile"
  start=$(proc_start_time "$pid")
  test_cmd_fails life_guard --alive "$pid" "$((start + 1))" 20
  test_cmd life_guard --alive "$pid" "$start" 2200
  start_build LAKE_RESIDENT_IDLE=2 LAKE_RESIDENT_IDLE_LOG="$LIFE_DECISIONS" -- turnstile
  second=$RB_PID second_out=$RB_OUT
  second_start=$(proc_start_time "$second")
  test_cmd poll 10 grep -q 'waiting for another Lake process' "$second_out"
  touch turnstile.open
  collect "$first"; want_exit 0; expect_resident "$first"
  test_exp "$(builder_of "$first")" = "$pid"
  test_cmd poll 60 test -f turnstile.waiting
  test_cmd life_guard --alive "$pid" "$start" 2200
  test_cmd proc_alive "$second" "$second_start"
  start_life_observer "$pid" "$start" "$second" 2000 6000
  open_life_observer
  touch turnstile.open
  collect "$second"; want_exit 0; expect_resident "$second"
  test_exp "$(builder_of "$second")" = "$pid"
  finish_life_observer
  LIFE_EVIDENCE=
}

# The build cap's cases: each build runs with the cap at 3, its exit decisions in CAP_DECISIONS and its watch log in
# CAP_WATCH_LOG (beside the workspace, where the watch takes a log), and its keep held at `publish` until keep.go
# exists, which it does but where a case removes it. A case adds its own settings for all its builds to CAP_ENVS.
cap_setup() {
  enter "$1"
  CAP_DECISIONS=$WORK/$1.exits.jsonl
  RESIDENT_CAPTURE_LOGS=$CAP_DECISIONS
  CAP_WATCH_LOG=$WORK/$1.watch.jsonl
  GATES+=("$PWD/keep.go")
  touch keep.go
  CAP_ENVS=(LAKE_RESIDENT_MAX_BUILDS=3 "LAKE_RESIDENT_IDLE_LOG=$CAP_DECISIONS" "LAKE_RESIDENT_WATCH_LOG=$CAP_WATCH_LOG"
    "LAKE_RESIDENT_WATCH_HOLD_KEEP=publish:$PWD/keep.go")
}
# cap_first_two: the case's first two builds, in one new process (CAP_PID, its start time CAP_START)
cap_first_two() {
  build "${CAP_ENVS[@]}" -- P
  want_exit 0
  expect_resident "$RB_PID"
  test_exp "$(rfield "$RB_PID" newProcess)" = true
  match_text 'Built P' "$RB_OUT"
  CAP_PID=$(builder_of "$RB_PID")
  CAP_START=$(proc_start_time "$CAP_PID")
  build "${CAP_ENVS[@]}" -- P
  want_exit 0
  expect_resident "$RB_PID"
  test_exp "$(builder_of "$RB_PID")" = "$CAP_PID"
}
# cap_third: the case's third build, of the targets given, in the process of the first two
cap_third() {
  build "${CAP_ENVS[@]}" -- "$@"
  want_exit 0
  expect_resident "$RB_PID"
  test_exp "$(builder_of "$RB_PID")" = "$CAP_PID"
}
# cap_status WHAT: the first line of `lake resident status` here (CAP_LINE) and its `<builds>/<buildCap>` (CAP_COUNTS,
# `none` where it gives none)
cap_status() {
  local out
  out=$(timeout 10 "$LAKE" resident status) || fail "$1: lake resident status did not answer"
  CAP_LINE=${out%%$'\n'*}
  CAP_COUNTS=none
  if [[ $CAP_LINE =~ \ builds=([0-9]+)\ buildCap=([0-9]+)$ ]]; then CAP_COUNTS=${BASH_REMATCH[1]}/${BASH_REMATCH[2]}; fi
}
# cap_running WHAT MS: the capped process runs for the next MS milliseconds
cap_running() {
  local end=$(($(now_ms) + $2))
  while [ "$(now_ms)" -lt "$end" ]; do
    proc_alive "$CAP_PID" "$CAP_START" || fail "$1: the capped process $CAP_PID exited while its last keep was held"
    sleep 0.1
  done
}
cap_exited() { ! proc_alive "$CAP_PID" "$CAP_START"; }
# cap_decided: the capped process has logged its exit decision with `reason: cap`
cap_decided() {
  jq -s -e --argjson pid "$CAP_PID" --argjson start "$CAP_START" \
    'any(.[]; .pid == $pid and .startTime == $start and .reason == "cap")' "$CAP_DECISIONS" >/dev/null 2>&1
}
# cap_gone WHAT: the capped process exits within 30 s, and its exit decision gives `reason: cap`
cap_gone() {
  poll 30 cap_exited || fail "$1: the capped process $CAP_PID still runs after 30 s"
  cap_decided || fail "$1: no exit decision of process $CAP_PID gives reason cap: $(cat "$CAP_DECISIONS" 2>/dev/null)"
}
# cap_object N: the case's N-th build object of its watch log (`kind: build`, one for each build's keep), or null
cap_object() {
  jq -s -c --argjson n "$1" '[.[] | select(.kind == "build")][$n - 1]' "$CAP_WATCH_LOG" 2>/dev/null || echo null
}
# cap_new CLIENT WHAT: client CLIENT, collected, built in a new process, not in the capped one
cap_new() {
  want_exit 0
  expect_resident "$1"
  [ "$(rfield "$1" newProcess)" = true ] || fail "$2: client $1 did not start a new process: $(rline "$1")"
  [ "$(builder_of "$1")" != "$CAP_PID" ] || fail "$2: client $1 built in the capped process $CAP_PID"
}

case_buildCap() {
  resident_on || return 0
  cap_setup buildCap
  cap_first_two
  wait_idle "$CAP_PID"
  cap_status buildCap
  [ "$CAP_COUNTS" = 2/3 ] ||
    fail "buildCap: the status before the third build does not give builds=2 buildCap=3: $CAP_LINE"
  test_cmd jq -e '.state == "idle" and .builds == 2 and .buildCap == 3' "$(resident_record "$CAP_PID")"
  cap_third P
  cap_gone buildCap
  build "${CAP_ENVS[@]}" -- -v P
  cap_new "$RB_PID" buildCap
  no_match_text 'Built P' "$RB_OUT" || fail "buildCap: the fourth build, the first of a new process, rebuilt P"
  echo "buildCap: process $CAP_PID exited after its third build's keep; the fourth build ran in process" \
    "$(builder_of "$RB_PID") (start time $(proc_start_time "$(builder_of "$RB_PID")"))"
}

# The third build's keep held at `publish`: the process runs on and gives `builds=3 buildCap=3`; once the hold ends, the
# keep publishes and the process exits
cap_keep_held() {
  cap_setup buildCapKeep
  cap_first_two
  rm keep.go
  cap_third P
  cap_status buildCapKeep
  [ "$CAP_COUNTS" = 3/3 ] ||
    fail "buildCapKeep: the status during the held keep does not give builds=3 buildCap=3: $CAP_LINE"
  test_cmd jq -e '.state == "building" and .builds == 3 and .buildCap == 3' "$(resident_record "$CAP_PID")"
  cap_running buildCapKeep 1500
  [ "$(cap_object 3)" = null ] || fail "buildCapKeep: the held keep published: $(cap_object 3)"
  touch keep.go
  cap_gone buildCapKeep
  jq -e '.stopped != true' <<<"$(cap_object 3)" >/dev/null ||
    fail "buildCapKeep: the third build's keep did not publish once its hold ended: $(cap_object 3)"
  build "${CAP_ENVS[@]}" -- P
  cap_new "$RB_PID" buildCapKeep
}
# With the background check held, so that it never ends: a client that arrives while the third build's keep is held
# stops it, and the keep publishes nothing; the client prints no waiting line and builds in a new process
cap_keep_stopped() {
  local fourth
  cap_setup buildCapKeepStop
  CAP_ENVS+=("LAKE_RESIDENT_WATCH_HOLD_CHECK=$PWD/check.go")
  GATES+=("$PWD/check.go")
  cap_first_two
  rm keep.go
  cap_third P
  [ "$(watch_value)" != on ] || fail "buildCapKeep: rule 10's check ended though its hold was not released"
  start_build "${CAP_ENVS[@]}" -- P
  fourth=$RB_PID
  collect "$fourth"
  cap_new "$fourth" buildCapKeep
  no_match_text 'waiting for another Lake process' "$RB_OUT" ||
    fail "buildCapKeep: the client that arrived during the held keep printed the waiting line"
  cap_gone buildCapKeep
  jq -e '.stopped == true and .stopPoint == "publish"' <<<"$(cap_object 3)" >/dev/null ||
    fail "buildCapKeep: the held keep that a client stopped did not end at publish: $(cap_object 3)"
  touch keep.go
}
# A client that arrives during the third build itself waits for it with the waiting line, then builds in a new process.
# Each build waits 3 s after it takes the turn (`LAKE_RESIDENT_TURN_DELAY_MS`), so that the waiting client, which takes
# the turn after the third build's keep, has not yet had its answer when the process gets a SIGTERM, 0.5 s after the
# exit decision, once the third build's client has left.
cap_during_build() {
  local third fourth fourth_out
  cap_setup buildCapDuring
  CAP_ENVS+=(LAKE_RESIDENT_TURN_DELAY_MS=3000)
  cap_first_two
  start_build "${CAP_ENVS[@]}" -- hold
  third=$RB_PID
  test_cmd poll 60 test -f started
  test_exp "$(active_builder)" = "$CAP_PID"
  start_build "${CAP_ENVS[@]}" -- P
  fourth=$RB_PID fourth_out=$RB_OUT
  test_cmd poll 10 grep -q 'waiting for another Lake process' "$fourth_out"
  touch go
  collect "$third"
  want_exit 0
  expect_resident "$third"
  test_exp "$(builder_of "$third")" = "$CAP_PID"
  poll 30 cap_decided || fail "buildCapKeep: process $CAP_PID logged no cap decision after its third build"
  sleep 0.5
  resident_signal TERM "$CAP_PID" "$CAP_START"
  collect "$fourth"
  [ "$RB_EXIT" = 0 ] || { cat "$RB_OUT"
    fail "buildCapKeep: the client that waited for the capped process's turn got no build after a SIGTERM"; }
  cap_new "$fourth" buildCapKeep
  cap_gone buildCapKeep
}
case_buildCapKeep() {
  resident_on || return 0
  cap_keep_held
  cap_keep_stopped
  cap_during_build
}

if [ -n "${RESIDENT_LIFE_CASES:-}" ]; then
  case $RESIDENT_LIFE_CASES in
    idleDefault|idleSetting|idleOrigin|idleHeldKeep|idleSlowRead|idleSecondBuild|idleWaitingClient|idleSilentSocket|orphanSilentSocket|orphanWaitingClient|failedDuringBuild|stoppedFreeing|stoppedBuilding|stoppedPastWait|recordGoneBuilding|buildCap|buildCapKeep)
      "case_$RESIDENT_LIFE_CASES" ;;
    *) fail "RESIDENT_LIFE_CASES names no selectable case of this test: $RESIDENT_LIFE_CASES" ;;
  esac
  resident_end
  exit 0
fi

# none + a high inherited fd, with no shell capable of closing it: start-failed.
enter noShellHighFd
exec 12> inherited-file
build LAKE_PUSH_SHELL="$PWD/no-such-shell" -- P
exec 12>&-
want_exit 0
expect_local "$RB_PID" start-failed
for pid in $(resident_pids); do wait_gone "$pid" 5; done

# starting + the timeout passes before the delayed process's first record.
enter startTimeout
build LAKE_RESIDENT_START_TIMEOUT=1 LAKE_RESIDENT_START_DELAY_MS=3000 -- P
want_exit 0
expect_local "$RB_PID" start-failed
for pid in $(resident_pids); do wait_gone "$pid" 5; done

case_idleDefault

case_idleSetting
case_idleOrigin
case_idleHeldKeep
case_idleSlowRead
case_idleSecondBuild
case_idleWaitingClient
case_idleSilentSocket
case_orphanSilentSocket
case_orphanWaitingClient
case_failedDuringBuild
case_buildCap
case_buildCapKeep

if resident_on; then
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

  # idle + SIGSTOP: the 5 s welcome deadline must end in SIGKILL, cleanup and a new process. Before the SIGKILL, the
  # client's retire note reads the process's thread count and each thread that it records stopped, with its CPU ticks,
  # and the age of the process's last line in the client log.
  enter stopped
  build -- P; want_exit 0; expect_resident "$RB_PID"
  OLD_BUILDER=$(builder_of "$RB_PID")
  record=$(record_for); old_prefix=${record%.json}
  wait_idle "$OLD_BUILDER"
  kill -STOP "$OLD_BUILDER"
  start_build -- P
  test_cmd poll 15 not_running "$RB_PID"
  collect "$RB_PID"; want_exit 0
  jq -se --argjson c "$RB_PID" --argjson p "$OLD_BUILDER" 'any(.[]; .clientPid == $c and any(.retired[]?;
      .server.pid == $p and .why == "no-answer" and (.threads | type == "array" and length > 0
        and all(.[]; (.state == "T" or .state == "t") and (.ticks | type == "number")))
      and (.threadCount | type == "number") and .threadCount >= (.threads | length)
      and (.lastLogAgeMs | type == "number")))' "$RLOG" >/dev/null ||
    fail "stopped: no line of client $RB_PID notes its retire of process $OLD_BUILDER with its thread count, each" \
      "thread that it records stopped with its ticks, and the age of the process's last log line:" \
      "$(jq -c --argjson c "$RB_PID" 'select(.clientPid == $c)' "$RLOG")"
  assert_new
  wait_gone "$OLD_BUILDER" 3
  test_cmd poll 5 files_gone "$old_prefix"

  case_stoppedFreeing
  case_stoppedBuilding
  case_stoppedPastWait
  case_recordGoneBuilding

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

/-! An in-flight compiler held at a bounded gate for the resident cancellation test. -/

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

/-! This compile must not start after its resident client's cancellation. -/

public section

def afterValue : Nat := slowValue
EOF
  cat > P.lean <<'EOF'
module
import P.After

/-! Orders the cancellation test's second compile after the gated one. -/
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

# reserved + the reserving client dies before its process is ready. One slot, so a new admission needs the
# reservation's.
enter starterKilled
if ! resident_on; then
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

# any + a build inside the resident's target: local, never queue behind its own caller.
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

# The SHA-256 of the Lake build's files starts at the first idle after a build, and waits while a build runs and while
# a build client waits for the turn. Each build of a case has the same piece delay (LAKE_RESIDENT_HASH_PIECE_DELAY_MS),
# which is part of the key; the hash sleeps it before each piece but the first.
#
# hashWaiterDies: a client that dies while it waits for the turn still counts as waiting until its handler takes the
# turn, which it then serves as a build whose client is gone. The hash, which starts at the first build's end, waits
# until that build has ended, and must then go on.
enter hashWaiterDies
GATES+=("$PWD/turnstile.open")
if resident_on; then
  start_build -- turnstile
  first=$RB_PID
  test_cmd poll 60 test -f turnstile.waiting
  start_build -- P
  waiter=$RB_PID waiter_out=$RB_OUT
  test_cmd poll 10 grep -q 'waiting for another Lake process' "$waiter_out"
  kill -KILL "$waiter"
  collect "$waiter"; want_exit 137
  touch turnstile.open
  collect "$first"; want_exit 0; expect_resident "$first"
  poll 30 hash_past 0 ||
    fail "the hash does not go on after a client died waiting for the turn: hash=$HASH_STATE pieces=$HASH_PIECES"
fi

# hashDuringBuild: two clients at once, with the same environment, limits and ignored signals, both at the target
# turnstile, which waits until the case opens it, once for each build. The second counts as waiting for the turn
# before it prints its waiting line, which the case reads before it opens the turnstile, and until it has set its build
# phase. So the hash, which starts at the first build's end, pauses at its first check, before any piece, and stays
# paused through the second build, whatever the size of the Lake build and however long that build takes to take the
# turn. Each build waits 200 ms between taking the turn and setting its phase (`LAKE_RESIDENT_TURN_DELAY_MS`), so that a
# hash that did not wait for the waiting client would read pieces then and fail the case. With the process off, no
# process answers `lake resident status --hash`: it prints nothing and exits 1.
enter hashDuringBuild
GATES+=("$PWD/turnstile.open")
if ! resident_on; then
  build -- P
  want_exit 0
  expect_resident "$RB_PID"
  set +e
  got=$(timeout 10 "$LAKE" resident status --hash 2>&1)
  rc=$?
  set -e
  test_exp "$rc:$got" = 1:
else
  start_build LAKE_RESIDENT_TURN_DELAY_MS=200 -- turnstile
  first=$RB_PID
  test_cmd poll 60 test -f turnstile.waiting
  # The process was idle before this build too, but the hash starts only once a build has ended
  hash_status
  test_exp "hash=$HASH_STATE pieces=$HASH_PIECES" = 'hash=waiting pieces=0'
  start_build LAKE_RESIDENT_TURN_DELAY_MS=200 -- turnstile
  second=$RB_PID second_out=$RB_OUT
  test_cmd poll 10 grep -q 'waiting for another Lake process' "$second_out"
  touch turnstile.open
  collect "$first"; want_exit 0; expect_resident "$first"
  pid=$(builder_of "$first")
  # From its start to its first check the hash reads `running pieces=0`
  wait_hash 30 paused
  test_exp "pieces=$HASH_PIECES" = pieces=0
  test_cmd poll 60 test -f turnstile.waiting
  sleep 1
  hash_status
  test_exp "hash=$HASH_STATE pieces=$HASH_PIECES" = 'hash=paused pieces=0'
  touch turnstile.open
  collect "$second"; want_exit 0; expect_resident "$second"
  test_exp "$(builder_of "$second")" = "$pid"
  wait_idle "$pid"
  poll 10 hash_past 0 ||
    fail "the hash does not go on once the process is idle: hash=$HASH_STATE pieces=$HASH_PIECES"
fi

# Two clients at once at the target turnstile, as in hashDuringBuild, so the hash, which starts at the first build's
# end, pauses before its first piece and stays paused through the second build. With no piece delay it ends with its
# reads after the second build; the 600 s idle period, from that build's end, keeps the process through them. As in
# hashDuringBuild, each build waits 200 ms after it takes the turn, when a hash that did not wait for the waiting client
# would read pieces.
enter hashPending
GATES+=("$PWD/turnstile.open")
if resident_on; then
  start_build LAKE_RESIDENT_TURN_DELAY_MS=200 LAKE_RESIDENT_IDLE=600 -- turnstile
  first=$RB_PID
  test_cmd poll 60 test -f turnstile.waiting
  start_build LAKE_RESIDENT_TURN_DELAY_MS=200 LAKE_RESIDENT_IDLE=600 -- turnstile
  second=$RB_PID second_out=$RB_OUT
  test_cmd poll 10 grep -q 'waiting for another Lake process' "$second_out"
  pid=$(active_builder)
  rec=$(resident_record "$pid") || fail "no record names the process $pid"
  no_sha256 "$rec"
  hash_status
  test_exp "$HASH_STATE" = waiting
  touch turnstile.open
  collect "$first"; want_exit 0; expect_resident "$first"
  test_cmd poll 60 test -f turnstile.waiting
  wait_hash 10 paused
  test_exp "pieces=$HASH_PIECES" = pieces=0
  no_sha256 "$rec"
  touch turnstile.open
  collect "$second"; want_exit 0; expect_resident "$second"
  test_exp "$(builder_of "$second")" = "$pid"
  wait_hash 300 done
  jq -e 'all(.lakeBuild[]; .sha256 | type == "string" and test("^[0-9a-f]{64}$"))' "$rec" >/dev/null ||
    fail "once the hash reads done, the record lacks a file's SHA-256: $(cat "$rec")"
  jq -r '.lakeBuild[] | "\(.sha256)  \(.path)"' "$rec" > digests
  test_cmd sha256sum --strict -c digests
fi

# The guard of each digest, called in no process by Guard.lean; then two processes of a toolchain copy whose Lake file is
# replaced, before the hash starts (during the first build) and while it runs. No client of the replacing file reaches
# such a process, so the case reads the process's record. The second process's hash sleeps an hour after its first
# piece, so it still runs when the case replaces the file, whatever the size of the copy's Lake build.
enter hashIdentity
head -c 200000 /dev/urandom > guard.bin
guard_file=$PWD/guard.bin
guard_sha=$(sha256sum guard.bin | cut -d' ' -f1)
(cd "$WORK" && test_cmd "$LAKE" env lean --run "$RESIDENT_TEST_DIR/Guard.lean" "$guard_file" "$guard_sha")
if resident_on; then
  own_lake=$LAKE
  toolchain_copy "$WORK/hashIdentity-toolchain"
  LAKE=$WORK/hashIdentity-toolchain/bin/lake
  lake_file=$(realpath "$LAKE")
  # Beside Lean, the copy takes Lake's library from the toolchain, not this test's: the workspace has no Lake
  # configuration to elaborate, and its module Held waits at a barrier while it is elaborated
  rm lakefile.lean P.lean
  printf 'name = "hashIdentity"\n[[lean_lib]]\nname = "Held"\n' > lakefile.toml
  cat > Held.lean <<EOF
module

/-! A module whose elaboration waits at a gate, for the resident hash identity test. -/

public section

#eval show IO Unit from do
  IO.FS.writeFile "$PWD/started" ""
  for _ in [0:1200] do
    if ← System.FilePath.pathExists "$PWD/go" then return
    IO.sleep 50
  throw (IO.userError "residentLife hashIdentity gate timed out")
def heldValue : Nat := 1
EOF
  start_build -- Held
  client=$RB_PID
  test_cmd poll 60 test -f started
  pid=$(active_builder)
  rec=$(resident_record "$pid") || fail "no record names the process $pid"
  hash_status
  test_exp "$HASH_STATE" = waiting
  replace_identity "$lake_file"
  touch go
  collect "$client"; want_exit 0; expect_resident "$client"
  test_exp "$(builder_of "$client")" = "$pid"
  no_digest_until_gone "$pid" "$rec" "$lake_file"
  build LAKE_RESIDENT_HASH_PIECE_DELAY_MS=3600000 -- Held
  want_exit 0
  expect_resident "$RB_PID"
  test_exp "$(rfield "$RB_PID" newProcess)" = true
  pid=$(builder_of "$RB_PID")
  wait_idle "$pid"
  rec=$(resident_record "$pid") || fail "no record names the process $pid"
  poll 10 hash_reading ||
    fail "the second process's hash does not run within 10 s: hash=$HASH_STATE pieces=$HASH_PIECES"
  replace_identity "$lake_file"
  no_digest_until_gone "$pid" "$rec" "$lake_file"
  LAKE=$own_lake
fi

# With an hour's sleep after each piece, the hash cannot end within the case, whatever the size of the Lake build
enter hashAbsent
GATES+=("$PWD/turnstile.open")
if resident_on; then
  slow=LAKE_RESIDENT_HASH_PIECE_DELAY_MS=3600000
  start_build "$slow" -- turnstile
  first=$RB_PID
  test_cmd poll 60 test -f turnstile.waiting
  pid=$(active_builder)
  rec=$(resident_record "$pid") || fail "no record names the process $pid"
  no_sha256 "$rec"
  touch turnstile.open
  collect "$first"; want_exit 0; expect_resident "$first"
  wait_idle "$pid"
  no_sha256 "$rec"
  poll 10 hash_reading ||
    fail "the hash does not run within 10 s of the first build's end: hash=$HASH_STATE pieces=$HASH_PIECES"
  # Back-to-back builds: two clients at once, with the same environment, limits and ignored signals; the second takes
  # the turn as the first ends
  start_build "$slow" -- turnstile
  second=$RB_PID
  test_cmd poll 60 test -f turnstile.waiting
  start_build "$slow" -- turnstile
  third=$RB_PID third_out=$RB_OUT
  test_cmd poll 10 grep -q 'waiting for another Lake process' "$third_out"
  no_sha256 "$rec"
  touch turnstile.open
  collect "$second"; want_exit 0; expect_resident "$second"
  test_cmd poll 60 test -f turnstile.waiting
  no_sha256 "$rec"
  touch turnstile.open
  collect "$third"; want_exit 0; expect_resident "$third"
  test_exp "$(builder_of "$second")" = "$pid"
  test_exp "$(builder_of "$third")" = "$pid"
  wait_idle "$pid"
  no_sha256 "$rec"
  wait_hash 10 running paused
  # An early exit while the hash is pending: the process removes its record and writes no digest before it
  kill -TERM "$pid"
  wait_gone "$pid" 5
  test_exp ! -e "$rec"
fi

resident_end
