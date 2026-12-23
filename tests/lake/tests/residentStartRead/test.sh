#!/usr/bin/env bash
source ../common.sh
source ../resident-lib.sh

# A new resident process publishes its port without waiting for its first read of the pod's memory (`/proc/meminfo`,
# here the file that LAKE_RESIDENT_MEMINFO names): until that read ends, its record gives the reading that the memory
# limit alone gives, and the read starts after the publish. Each case is the first build of a new process, in a
# workspace of one module of its own, with an 8 GiB limit and the default share but where it says otherwise:
# - slowRead: with a 5000 ms wait after each memory read (LAKE_RESIDENT_MEMINFO_DELAY_MS), the build returns in under
#   4 s. The record that first gives the port (`watch_publish`) gives the limit, the guard's line, the share and why it
#   is that share, and says that the first read has not ended, its reading off; once that read ends, the record gives
#   its reading.
# - noLimit: as slowRead, with a limit file that does not exist: the record that first gives the port gives no limit,
#   guard's line or share, and says that the first read has not ended and why the limit gives none; once that read
#   ends, the record gives that read's reason.
# - firstRead: with no wait, the first read starts after the publish and ends within 1 s of it. LAKE_RESIDENT_MEMINFO
#   is a FIFO whose one writer feeds the first read, so that each later read waits in its open and `lake resident
#   status` gives the first read's start and length (`memoryReads=1`) whenever the case asks. The publish follows the
#   client's reservation (its pod entry's deadline less the start timeout) and the last look of `watch_publish` that
#   found no port; the case bounds the read's end from the later of the two. The three times are CLOCK_MONOTONIC's, the
#   clock of `IO.monoMsNow`.

./clean.sh

# The process and its record are read from Linux's /proc
if [ "$UNAME" != Linux ]; then
  echo "Skipping test: the resident Lake process is read through Linux's /proc"
  exit 0
fi

resident_setup

# Also stops the FIFO's writer and the watch that a failed case leaves running.
start_cleanup() {
  local rc=$? j
  set +e
  for j in $(jobs -p); do kill "$j" 2>/dev/null; done
  (exit $rc)
  resident_cleanup
}
trap start_cleanup EXIT

# The memory settings take their defaults. Each case's process runs until the trap stops it, so three run at once.
unset LAKE_RESIDENT_MEMORY_SHARE LAKE_RESIDENT_GUARD_PERCENT LAKE_RESIDENT_MEMORY_MARGIN LAKE_RESIDENT_MEMINFO_DELAY_MS
export LAKE_RESIDENT_POD_MAX=3 LAKE_RESIDENT_IDLE=300 LAKE_RESIDENT_START_TIMEOUT=35 LAKE_ARTIFACT_CACHE=false

mkdir -p work && cd work
WORK=$(pwd -P)
MEMINFO_TEXT='MemTotal:        8388608 kB\nAnonPages:            0 kB\n'
printf '8589934592\n' > memlimit
export LAKE_RESIDENT_MEMLIMIT=$WORK/memlimit
# The record's `memory` at the 8 GiB limit: the guard's line at 75% of it, the default share 1 GiB below that line
LIMIT8=".memory.limit == 8589934592 and .memory.guardLine == 6442450944 and .memory.share == 5368709120
  and (.memory.why | contains(\"the share is the guard's line, 75% of the limit, less 1073741824 bytes\"))"
PENDING="$LIMIT8 and .memory.on == false and (.memory.why | contains(\"has not ended\"))"
READ="$LIMIT8 and .memory.on == true"

# make_ws DIR: a workspace of one module, `W`
make_ws() {
  mkdir -p "$1"
  printf 'name = "w"\ndefaultTargets = ["W"]\n\n[[lean_lib]]\nname = "W"\n' > "$1/lakefile.toml"
  printf 'module\n\n/-! The one module of a residentStartRead workspace. -/\n\ndef w : Nat := 1\n' > "$1/W.lean"
}

# watch_publish WS OUT: in the background, looks every 2 ms at the records of the test's private directory until one of
# workspace WS gives a port, then writes OUT, `{"lo": <ms>, "record": <that record>}`: `lo` is the CLOCK_MONOTONIC time,
# in milliseconds, at which the last look that found no such port began, so that the process published its port after
# it. Returns once a first look has found none (it creates OUT.ready); sets WATCH_PID.
watch_publish() {
  "${PYTHON:-python3}" -c 'import glob, json, os, sys, time
ws, out, d = sys.argv[1:4]
start = time.monotonic_ns() // 1000000
lo = None
while True:
    t = time.monotonic_ns() // 1000000
    for f in glob.glob(os.path.join(d, "*.json")):
        try:
            with open(f) as h: rec = json.load(h)
        except (OSError, ValueError):
            continue
        if isinstance(rec, dict) and rec.get("workspace") == ws and rec.get("port", 0) > 0:
            if lo is None: sys.exit("the first look found the port of " + ws)
            with open(out + ".new", "w") as h: json.dump({"lo": lo, "record": rec}, h)
            os.rename(out + ".new", out)
            sys.exit(0)
    if lo is None: open(out + ".ready", "w").close()
    if t - start > 60000: sys.exit("no record of " + ws + " gave a port within 60 s")
    lo = t
    time.sleep(0.002)' "$1" "$2" "$LAKE_RESIDENT_DIR" &
  WATCH_PID=$!
  poll 10 test -e "$2.ready" || fail "the watch of the record's port of $1 did not start within 10 s"
}

# published WHAT OUT: waits for `watch_publish`, then sets PUB_LO and PUB_RECORD from its OUT
published() {
  wait "$WATCH_PID" || fail "$1: the watch of the record's port failed"
  PUB_LO=$(jq -r '.lo' "$2")
  PUB_RECORD=$(jq -c '.record' "$2")
}

# memory_status WHAT DIR: the memory read fields of `lake resident status` in DIR; sets MR_COUNT, MR_AT and MR_MS
memory_status() {
  local out line
  out=$(cd "$2" && timeout 10 "$LAKE" resident status) || fail "$1: lake resident status did not answer"
  line=${out##*$'\n'}
  [[ $line =~ ^memoryReads=([0-9]+)\ memoryReadAtMs=([0-9]+)\ memoryReadMs=([0-9]+)$ ]] ||
    fail "$1: status lacks the memory read fields: $out"
  MR_COUNT=${BASH_REMATCH[1]} MR_AT=${BASH_REMATCH[2]} MR_MS=${BASH_REMATCH[3]}
}
read_ended() { memory_status "$@"; [ "$MR_COUNT" -gt 0 ]; }

# record_is PID COND: the record of process PID meets the jq condition COND
record_is() { resident_record_json "$1" | jq -e "$2" >/dev/null; }

# release_fifo FIFO: each read that waits in its open of FIFO gets an end of file, and each later read a regular file
release_fifo() {
  printf "$MEMINFO_TEXT" > "$1.next"
  "${PYTHON:-python3}" -c 'import os, sys
try:
    fd = os.open(sys.argv[1], os.O_WRONLY | os.O_NONBLOCK)
except OSError:
    fd = None
os.rename(sys.argv[1] + ".next", sys.argv[1])
if fd is not None: os.close(fd)' "$1"
}

if ! resident_on; then
  make_ws "$WORK/off"
  cd "$WORK/off"
  rbuild --
  want_exit 0
  expect_resident "$RB_PID"
  resident_end
  exit 0
fi

case_slowRead() {
  echo "== slowRead"
  local ws=$WORK/slow t0 ms p
  make_ws "$ws"
  printf "$MEMINFO_TEXT" > slow.meminfo
  watch_publish "$ws" "$WORK/slow.publish"
  cd "$ws"
  t0=$(now_ms)
  rbuild LAKE_RESIDENT_MEMINFO="$WORK/slow.meminfo" LAKE_RESIDENT_MEMINFO_DELAY_MS=5000 --
  ms=$(($(now_ms) - t0))
  cd "$WORK"
  want_exit 0
  expect_resident "$RB_PID"
  expect_new "$RB_PID" true
  echo "slowRead: the first build of a new process returned after $ms ms"
  [ "$ms" -lt 4000 ] || fail "slowRead: the first build of a new process did not return within 4000 ms with a 5000 ms \
memory read; it took $ms ms"
  published slowRead "$WORK/slow.publish"
  jq -e "$PENDING" <<<"$PUB_RECORD" >/dev/null || fail "slowRead: the record that gives the port lacks the limit, the \
guard's line or the share and its why, or does not say that the first read has not ended: $(jq -c .memory <<<"$PUB_RECORD")"
  p=$(builder_of "$RB_PID")
  poll 15 record_is "$p" "$READ" || fail "slowRead: the record of process $p does not give the first read's reading \
within 15 s: $(resident_record_json "$p" | jq -c .memory)"
}

case_noLimit() {
  echo "== noLimit"
  local ws=$WORK/nolimit p
  make_ws "$ws"
  printf "$MEMINFO_TEXT" > nolimit.meminfo
  watch_publish "$ws" "$WORK/nolimit.publish"
  cd "$ws"
  rbuild LAKE_RESIDENT_MEMINFO="$WORK/nolimit.meminfo" LAKE_RESIDENT_MEMLIMIT="$WORK/no-such-limit" \
    LAKE_RESIDENT_MEMINFO_DELAY_MS=5000 --
  cd "$WORK"
  want_exit 0
  expect_resident "$RB_PID"
  expect_new "$RB_PID" true
  published noLimit "$WORK/nolimit.publish"
  jq -e '.memory.on == false and .memory.limit == null and .memory.guardLine == null and .memory.share == null
    and (.memory.why | contains("has not ended; no readable limit"))' <<<"$PUB_RECORD" >/dev/null ||
    fail "noLimit: the record that gives the port does not say that the first read has not ended and that no limit \
reads: $(jq -c .memory <<<"$PUB_RECORD")"
  p=$(builder_of "$RB_PID")
  poll 15 record_is "$p" '.memory.on == false and (.memory.why | startswith("no readable limit"))' ||
    fail "noLimit: the record of process $p does not give the first read's reason within 15 s: \
$(resident_record_json "$p" | jq -c .memory)"
}

case_firstRead() {
  echo "== firstRead"
  local ws=$WORK/first fifo=$WORK/first.meminfo feeder p res bound
  make_ws "$ws"
  mkfifo "$fifo"
  # Its one writer meets the first read's open, feeds that read and closes: each later read waits in its open
  ( printf "$MEMINFO_TEXT" > "$fifo" ) &
  feeder=$!
  watch_publish "$ws" "$WORK/first.publish"
  cd "$ws"
  rbuild LAKE_RESIDENT_MEMINFO="$fifo" --
  cd "$WORK"
  want_exit 0
  expect_resident "$RB_PID"
  expect_new "$RB_PID" true
  p=$(builder_of "$RB_PID")
  poll 10 not_running "$feeder" || fail "firstRead: no memory read of process $p opened the FIFO within 10 s"
  published firstRead "$WORK/first.publish"
  poll 10 read_ended firstRead "$ws" || fail "firstRead: no memory read of process $p ended within 10 s"
  [ "$MR_COUNT" = 1 ] ||
    fail "firstRead: memoryReads=$MR_COUNT, not 1: a read after the first did not wait in its open of the FIFO"
  record_is "$p" "$READ" ||
    fail "firstRead: the record of process $p does not give the first read's reading: $(resident_record_json "$p")"
  res=$(jq -r --arg ws "$ws" 'select(.workspace == $ws) | .deadline' "$LAKE_RESIDENT_POD_DIR"/pod/*.json) || true
  [[ $res =~ ^[0-9]+$ ]] || fail "firstRead: no pod entry of $ws gives one deadline: $res"
  res=$((res - LAKE_RESIDENT_START_TIMEOUT * 1000))
  bound=$((res > PUB_LO ? res : PUB_LO))
  echo "firstRead: the first read started at $MR_AT ms and took $MR_MS ms; the client reserved at $res ms, and the" \
    "last look without the port began at $PUB_LO ms"
  [ "$MR_AT" -ge "$bound" ] ||
    fail "firstRead: the first memory read started at $MR_AT ms, before the publish of the port (after $bound ms)"
  [ $((MR_AT + MR_MS - bound)) -le 1000 ] ||
    fail "firstRead: the first memory read ended $((MR_AT + MR_MS - bound)) ms after a time before the publish, over 1000 ms"
  release_fifo "$fifo"
}

case_slowRead
case_noLimit
case_firstRead

resident_end
