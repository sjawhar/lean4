#!/usr/bin/env bash
source ../common.sh
source ../resident-lib.sh

# The resident process's life. Cases: `noShellHighFd` (no shell can close an inherited descriptor above 9:
# start-failed), `startTimeout` (no record within the start timeout: start-failed), `idleDefault` and `idleSetting` (the
# idle period), `twoAtOnce` (two clients of one workspace share one process), `killed`, `stopped` and `staleRecord` (a
# dead, stopped or stale process is replaced), `clientKilled` and `processKilled` (a death during a build),
# `starterKilled` (a reservation whose client died before its process was ready: a late process exits without loading,
# and after the reservation's deadline the next client retires the slot and proves the exit before it admits a new
# process), `nested` (a build inside a resident build), and the SHA-256 of the Lake build's files, which a process
# computes from the end of its first build, while it is idle (read with `lake resident status --hash`):
# - `hashDuringBuild`: the hash reads `waiting pieces=0` during the first build and has started once it ends; while a
#   second build, queued behind the first, waits at a barrier, it reads `paused` with the same count 1 s apart; and it
#   goes on once the process is idle again.
# - `hashPending`: the record writes of a first build and of a second build queued behind it give no `sha256`; once the
#   hash reads `done`, the record gives each file's digest as `sha256sum` gives it.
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
# hash_pieces RECORD: the reads of the hash of RECORD's Lake build (`sha256FileWith`): for each file, its size divided
# by 64 KiB, rounded up, and one more read at its end, which gives no bytes
hash_pieces() { jq '[.lakeBuild[].size | (. + 65535) / 65536 | floor + 1] | add' "$1"; }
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

# The idle default is 30 minutes, and the pod maximum is 1, independently of harness settings.
# Reading config tests the default without a thirty-minute sleep.
echo 'case idleDefault'
env -u LAKE_RESIDENT_IDLE -u LAKE_RESIDENT_POD_MAX timeout 30 "$LAKE" resident config > "$WORK/default.config"
grep -Fx 'LAKE_RESIDENT_IDLE=1800 (default)' "$WORK/default.config"
grep -Fx 'LAKE_RESIDENT_POD_MAX=1 (default)' "$WORK/default.config"

# Even in the process-off run the setting's ordinary build must succeed and log reason off.
enter idleSetting
if ! resident_on; then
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

# The SHA-256 of the Lake build's files starts at the first idle after a build, and waits while a build runs. Each build
# of a case has the same piece delay (LAKE_RESIDENT_HASH_PIECE_DELAY_MS), which is part of the key. The hash sleeps that
# delay before each piece but the first, so a hash of P pieces (`hash_pieces`) sleeps P - 1 times, and it shows a pause
# only once the sleep in progress has ended. Each case's delay holds for any P from 2 up: P is 2 for a Lake build of one
# file of at most 64 KiB, such as a toolchain copy of a dynamically linked `lake`, whose libraries lie outside the copy,
# and about 4,170 for a static `lake` of about 270 MB. With the process off, no process answers
# `lake resident status --hash`: it prints nothing and exits 1.
#
# hashDuringBuild: two clients at once, with the same environment, limits and ignored signals, both at the target
# turnstile, which waits until the case opens it, once for each build. The second waits for the first's turn and takes
# it as soon as the first build's thread, which has just started the hash (`Server.handle`: `endBuild`, then the turn's
# unlock), releases it, and then sets the build phase that the hash reads. The hash's second piece comes only after its
# first sleep, 10 s: the case rests on that handoff, from the hash's start to the second build's phase, taking less than
# those 10 s, so that the hash is still pending when it reads the phase; no event lets the case wait for it, so with a
# Lake build of 2 pieces a longer stall reads the hash's end before the build. The hash's check before the first piece,
# with no sleep, can come before or after that, so after the first build it reads `running` or `paused`. Its pause shows
# once the first sleep has ended, which the 300 attempts, 0.1 s apart, of the wait for it outlast.
enter hashDuringBuild
GATES+=("$PWD/turnstile.open")
if ! resident_on; then
  build LAKE_RESIDENT_HASH_PIECE_DELAY_MS=10000 -- P
  want_exit 0
  expect_resident "$RB_PID"
  set +e
  out=$(timeout 10 "$LAKE" resident status --hash 2>&1)
  rc=$?
  set -e
  test_exp "$rc:$out" = 1:
else
  start_build LAKE_RESIDENT_HASH_PIECE_DELAY_MS=10000 -- turnstile
  first=$RB_PID
  test_cmd poll 60 test -f turnstile.waiting
  # The process was idle before this build too, but the hash starts only once a build has ended
  hash_status
  test_exp "hash=$HASH_STATE pieces=$HASH_PIECES" = 'hash=waiting pieces=0'
  start_build LAKE_RESIDENT_HASH_PIECE_DELAY_MS=10000 -- turnstile
  second=$RB_PID second_out=$RB_OUT
  test_cmd poll 10 grep -q 'waiting for another Lake process' "$second_out"
  touch turnstile.open
  collect "$first"; want_exit 0; expect_resident "$first"
  pid=$(builder_of "$first")
  wait_hash 30 running paused
  test_cmd poll 60 test -f turnstile.waiting
  # While the build waits at its barrier, the hash waits before its next piece
  wait_hash 30 paused
  held=$HASH_PIECES
  sleep 1
  hash_status
  test_exp "hash=$HASH_STATE pieces=$HASH_PIECES" = "hash=paused pieces=$held"
  touch turnstile.open
  collect "$second"; want_exit 0; expect_resident "$second"
  test_exp "$(builder_of "$second")" = "$pid"
  wait_idle "$pid"
  poll 10 hash_past "$held" ||
    fail "the hash does not go on past $held pieces once the process is idle: hash=$HASH_STATE pieces=$HASH_PIECES"
fi

# Two clients at once at the target turnstile, as in hashDuringBuild, so the hash, which starts at the first build's
# end, waits through the second build. The delay comes from `hash_pieces` of a process that a build in `probe`, a
# workspace of its own, starts: about 10 s of sleep in all, at most 5 s at a time. The case rests, as hashDuringBuild
# does, on the second build's phase coming before the hash's last piece, which comes about 10 s after the hash's start,
# 5 s for a Lake build of 2 pieces; its pause shows once the sleep in progress has ended; and once the second build has
# ended, its sleeps add up to less than 10 s plus 1 ms a piece (12.5 s for about 4,170 pieces), besides its reads,
# against the 600 s idle period that starts at that end and the wait for `done`, which makes 3,000 attempts 0.1 s apart.
enter hashPending
GATES+=("$PWD/turnstile.open")
if resident_on; then
  mkdir probe
  printf 'name = "probe"\n[[lean_lib]]\nname = "P"\n' > probe/lakefile.toml
  cp P.lean probe/P.lean
  cd probe
  build -- P
  want_exit 0; expect_resident "$RB_PID"
  probe_rec=$(resident_record "$(builder_of "$RB_PID")") || fail "no record names the process $(builder_of "$RB_PID")"
  pieces=$(hash_pieces "$probe_rec")
  cd ..
  stop_residents
  delay=$(((10000 + pieces - 2) / (pieces - 1)))
  if [ "$delay" -gt 5000 ]; then delay=5000; fi
  start_build "LAKE_RESIDENT_HASH_PIECE_DELAY_MS=$delay" LAKE_RESIDENT_IDLE=600 -- turnstile
  first=$RB_PID
  test_cmd poll 60 test -f turnstile.waiting
  start_build "LAKE_RESIDENT_HASH_PIECE_DELAY_MS=$delay" LAKE_RESIDENT_IDLE=600 -- turnstile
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
