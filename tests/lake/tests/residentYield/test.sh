#!/usr/bin/env bash
source ../common.sh
source ../resident-lib.sh

# The resident process exits on its own when the pod's memory, read as Legion's memory guard reads it (`AnonPages` of
# /proc/meminfo against the cgroup's limit), passes a share below the guard's line (S9; the plan's "The memory guard
# (S9)"). `LAKE_RESIDENT_MEMINFO` and `LAKE_RESIDENT_MEMLIMIT` point the process at files that this test writes from
# the fixtures. Each case is a row of the plan's state table or of its test rows:
# - reader: the record's `memory` object for the gVisor and runc fixtures, cgroup v1 and v2 limits, no limit, a limit
#   of 1 << 62 or more, and the default files.
# - defaultShare: at an 8 GiB limit the default share is 5,368,709,120 bytes, 1 GiB below the guard's line (75%), and
#   `lake resident config` gives the defaults; each setting moves the share.
# - idleCross: AnonPages rises in steps of 256 MiB; the idle process outlives each step below the share and exits
#   within 2 s of the step that passes it.
# - quickCross: AnonPages rises by 512 MiB at once, from below the share to above it and below the guard's line; the
#   idle process exits within 2 s, in each of 3 rounds (a reader slower than the plan's 500 ms would pass one round by
#   chance).
# - buildCross: AnonPages passes the share during a build; the process does not exit during the build, the build's
#   output, status and `.olean` files equal those of a reference build, and the process exits after the build.
# With the process off (`LAKE_RESIDENT=0` in the run), buildCross's builds run and log `reason: off`, and
# `lake resident config` is read; the cases that need a live process do not run.
#
# fixtures/ (the plan's "The four lists"): `meminfo-gvisor.txt`, `cat /proc/meminfo` in a LINUX issue pod (gVisor);
# `limit-v1.txt`, `cat /sys/fs/cgroup/memory/memory.limit_in_bytes` there; `meminfo-runc.txt`, `cat /proc/meminfo` in a
# runc builds-linux Job; `memory.max-number.txt`, `cat /sys/fs/cgroup/memory.max` there.
# `memory.max-max.txt` is synthetic: "max" plus a newline, the unlimited value documented in
# https://docs.kernel.org/admin-guide/cgroup-v2.html ("memory.max", "The default is max").

./clean.sh

if [ "$UNAME" != Linux ]; then
  echo "residentYield runs on Linux only: the resident process reads /proc"
  exit 0
fi

FIX=$PWD/fixtures
resident_setup

# Also stops the clients that a failed case leaves running in the background.
on_exit() {
  local rc=$? j
  set +e
  for j in $(jobs -p); do kill "$j" 2>/dev/null; done
  (exit "$rc")
  resident_cleanup
}
trap on_exit EXIT

# The test sets each setting it depends on: the memory settings take their defaults, one process at a time, and an
# idle period long enough that no process exits for it during a case (the trap stops them).
unset LAKE_RESIDENT_MEMORY_SHARE LAKE_RESIDENT_GUARD_PERCENT LAKE_RESIDENT_MEMORY_MARGIN LAKE_RESIDENT_POD_MAX
export LAKE_RESIDENT_IDLE=300
export LAKE_ARTIFACT_CACHE=false

mkdir -p work && cd work
WORK=$PWD

LIMIT8=8589934592
GUARD8=6442450944
SHARE8=5368709120
SHARE8_KB=5242880
STEP_KB=262144
LIMIT_V1=$FIX/limit-v1.txt
BASE=$WORK/meminfo.base
cp "$FIX/meminfo-gvisor.txt" "$BASE"
# Every build reads the gVisor fixture unless its case names other files, so that the host's memory ends no process.
export LAKE_RESIDENT_MEMINFO=$BASE LAKE_RESIDENT_MEMLIMIT=$LIMIT_V1

WHY='(.memory.why | type == "string" and length > 0)'
ON8=".memory.on == true and .memory.limit == $LIMIT8 and .memory.guardLine == $GUARD8 and .memory.share == $SHARE8 and $WHY"
OFF=".memory.on == false and $WHY"

process_on() { [ "$RESIDENT_OFF" = 0 ]; }

now_ms() { date +%s%3N; }

# alive PID: the process runs and is not a zombie.
alive() {
  local s
  s=$(cat "/proc/$1/stat" 2>/dev/null) || return 1
  s=${s##*) }
  [ "${s%% *}" != Z ]
}

# stays_alive PID MS WHAT: process PID runs for the next MS milliseconds.
stays_alive() {
  local t0
  t0=$(now_ms)
  while [ $(($(now_ms) - t0)) -lt "$2" ]; do
    alive "$1" || fail "process $1 exited $(($(now_ms) - t0)) ms into $3"
    sleep 0.05
  done
}

# gone_within PID T0 MS: process PID ends at most MS milliseconds after T0 (`now_ms`); sets GONE_MS.
gone_within() {
  while alive "$1"; do
    [ $(($(now_ms) - $2)) -le "$3" ] || fail "process $1 still runs $(($(now_ms) - $2)) ms after the crossing (bound $3 ms)"
    sleep 0.05
  done
  GONE_MS=$(($(now_ms) - $2))
}

# The record (`<id>.json`) whose `pid` is PID, or nothing.
record_of() {
  local f
  for f in "$LAKE_RESIDENT_DIR"/*.json; do
    [ -f "$f" ] || continue
    jq -c --argjson p "$1" 'select(.pid == $p)' "$f" 2>/dev/null || true
  done | tail -n 1
}

# rec_ok PID COND WHAT: the record of process PID meets the jq condition COND.
rec_ok() {
  local rec
  rec=$(record_of "$1")
  [ -n "$rec" ] || fail "$3: no record of process $1"
  jq -e "$2" <<<"$rec" >/dev/null || fail "$3: want $2; memory: $(jq -c .memory <<<"$rec")"
}

# await_client PID SECS: waits up to SECS seconds for the background client PID, then sets RB_EXIT; past the
# deadline it kills the client and fails.
await_client() {
  for _ in $(seq $(($2 * 10))); do
    if ! kill -0 "$1" 2>/dev/null; then rwait "$1"; return 0; fi
    sleep 0.1
  done
  kill -KILL "$1" 2>/dev/null || true
  rwait "$1"
  fail "client $1 still ran after $2 s"
}

# wait_file PATH SECS: waits up to SECS seconds for PATH to exist.
wait_file() {
  for _ in $(seq $(($2 * 10))); do
    [ -e "$1" ] && return 0
    sleep 0.1
  done
  return 1
}

expect_ok() {
  [ "$RB_EXIT" = 0 ] || { cat "$RB_OUT"; fail "the build of client $RB_PID exited with $RB_EXIT"; }
}

expect_new() {
  [ "$(rfield "$1" newProcess)" = "$2" ] || fail "client $1: want newProcess $2; line: $(rline "$1")"
}

need_fixture() {
  [ -f "$FIX/$1" ] || fail "fixtures/$1 is missing"
}

# field_kb FILE FIELD: the value (kB) of a /proc/meminfo field.
field_kb() {
  awk -v f="$2:" '$1 == f { print $2 }' "$1"
}

# set_meminfo FILE FIELD KB: FIELD of the meminfo file FILE becomes KB, in /proc/meminfo's layout. The file is
# replaced by a rename, so a read never sees half of it; the process reads the file by its path at each read.
set_meminfo() {
  local line
  grep -q "^$2:" "$1" || fail "$1 has no $2 line"
  line=$(printf '%-16s%8s kB' "$2:" "$3")
  sed "s/^$2:.*/$line/" "$1" > "$1.new"
  mv -f "$1.new" "$1"
}

# ybuild MEMINFO LIMIT [NAME=VALUE ...] -- [ARGS]: `rbuild` in package `y` with these files.
ybuild() {
  local mi=$1 lim=$2
  shift 2
  cd "$WORK/y"
  rbuild LAKE_RESIDENT_MEMINFO="$mi" LAKE_RESIDENT_MEMLIMIT="$lim" "$@"
  cd "$WORK"
}

# mem_case NAME MEMINFO LIMIT COND [NAME=VALUE ...]: the first build of a new process with these files (and
# settings); its record meets the jq condition COND. Sets MC_PID.
mem_case() {
  local name=$1 mi=$2 lim=$3 cond=$4
  shift 4
  echo "== $name"
  stop_residents
  ybuild "$mi" "$lim" "$@" --
  expect_ok
  expect_resident "$RB_PID"
  expect_new "$RB_PID" true
  MC_PID=$(builder_of "$RB_PID")
  rec_ok "$MC_PID" "$cond" "$name"
}

# Package `y`: `Y` imports `Y.B`, which imports `Y.A`; `Y.A`'s declaration is public, since `Y.B` uses it.
mkdir -p y/Y
printf 'name = "y"\ndefaultTargets = ["Y"]\n\n[[lean_lib]]\nname = "Y"\n' > y/lakefile.toml
printf 'module\n\nimport Y.B\n\n/-! The root module of the residentYield test package. -/\n' > y/Y.lean
printf 'module\n\n/-! A module of the residentYield test package. -/\n\npublic section\n\ndef A.v : Nat := 1\n' > y/Y/A.lean
printf 'module\n\nimport Y.A\n\n/-! A module of the residentYield test package. -/\n\ndef B.v : Nat := A.v + 1\n' > y/Y/B.lean

[ "$(<"$LIMIT_V1")" = "$LIMIT8" ] || fail "fixtures/limit-v1.txt: want $LIMIT8"
[ "$(field_kb "$BASE" MemTotal)" = 8388608 ] || fail "fixtures/meminfo-gvisor.txt: want MemTotal 8388608 kB"
[ "$(field_kb "$BASE" AnonPages)" -lt "$SHARE8_KB" ] || fail "fixtures/meminfo-gvisor.txt: want AnonPages below the share"

# The reading with the default files, /proc/meminfo and the cgroup's limit: its expected record is computed from them.
reader_default_files() {
  local mt anon lim="" cond
  mt=$(field_kb /proc/meminfo MemTotal)
  anon=$(field_kb /proc/meminfo AnonPages)
  if [ -r /sys/fs/cgroup/memory/memory.limit_in_bytes ]; then
    lim=$(</sys/fs/cgroup/memory/memory.limit_in_bytes)
  elif [ -r /sys/fs/cgroup/memory.max ]; then
    lim=$(</sys/fs/cgroup/memory.max)
  fi
  echo "== reader default-files (MemTotal $mt kB, AnonPages $anon kB, limit ${lim:-none})"
  cond=$OFF
  if [[ $lim =~ ^[0-9]+$ ]] && [ "$lim" -lt $((1 << 62)) ] && [ $((mt * 1024)) -le "$lim" ]; then
    cond=".memory.on == true and .memory.limit == $lim"
  fi
  stop_residents
  cd "$WORK/y"
  rbuild -u LAKE_RESIDENT_MEMINFO -u LAKE_RESIDENT_MEMLIMIT --
  cd "$WORK"
  expect_ok
  expect_resident "$RB_PID"
  expect_new "$RB_PID" true
  if [ "$cond" != "$OFF" ] && [ $((anon * 1024)) -ge $((lim / 100 * 75 - 1073741824 - 536870912)) ]; then
    # The pod's own memory near the share ends the process, as it must, perhaps before its record is read.
    echo "the pod's AnonPages is within 512 MiB of the default share: the record is not read"
    return 0
  fi
  rec_ok "$(builder_of "$RB_PID")" "$cond" "reader default-files"
}

case_reader() {
  process_on || return 0
  local n cond
  need_fixture meminfo-runc.txt
  need_fixture memory.max-number.txt
  need_fixture memory.max-max.txt
  # gVisor: /proc/meminfo is the pod's, and its MemTotal equals the cgroup v1 limit, so the reading is on. Its reads
  # of the fixture's AnonPages (1.8 GiB, below the share) end nothing.
  mem_case "reader gvisor-v1" "$BASE" "$LIMIT_V1" "$ON8"
  stays_alive "$MC_PID" 1200 "its reads of AnonPages below the share"
  # MemTotal 1 kB above the limit: /proc/meminfo is not the pod's.
  cp "$BASE" "$WORK/meminfo.above"
  set_meminfo "$WORK/meminfo.above" MemTotal 8388609
  mem_case "reader memtotal-above" "$WORK/meminfo.above" "$LIMIT_V1" "$OFF"
  # runc: /proc/meminfo is the node's, above the Job's cgroup v2 limit, so the reading is off and no AnonPages ends
  # the process.
  n=$(<"$FIX/memory.max-number.txt")
  [[ $n =~ ^[0-9]+$ ]] || fail "fixtures/memory.max-number.txt holds no number: $n"
  cp "$FIX/meminfo-runc.txt" "$WORK/meminfo.runc"
  mem_case "reader runc-v2" "$WORK/meminfo.runc" "$FIX/memory.max-number.txt" "$OFF"
  set_meminfo "$WORK/meminfo.runc" AnonPages "$(field_kb "$WORK/meminfo.runc" MemTotal)"
  stays_alive "$MC_PID" 1500 "AnonPages at MemTotal with the reading off"
  # The cgroup v2 file's number is the limit.
  cond=$OFF
  if [ $((8388608 * 1024)) -le "$n" ] && [ "$n" -lt $((1 << 62)) ]; then cond=".memory.on == true and .memory.limit == $n"; fi
  mem_case "reader gvisor-v2" "$BASE" "$FIX/memory.max-number.txt" "$cond"
  # No limit: cgroup v2's `max`, no limit file, a limit of 1 << 62, and cgroup v1's value for no limit.
  [ "$(<"$FIX/memory.max-max.txt")" = max ] || fail "fixtures/memory.max-max.txt: want max"
  mem_case "reader v2-max" "$BASE" "$FIX/memory.max-max.txt" "$OFF"
  mem_case "reader no-limit-file" "$BASE" "$WORK/no-such-limit" "$OFF"
  echo $((1 << 62)) > "$WORK/limit.1-62"
  mem_case "reader limit-1-62" "$BASE" "$WORK/limit.1-62" "$OFF"
  echo 9223372036854771712 > "$WORK/limit.v1-none"
  mem_case "reader v1-no-limit" "$BASE" "$WORK/limit.v1-none" "$OFF"
  reader_default_files
}

case_defaultShare() {
  echo "== defaultShare: lake resident config"
  local cfg l
  cfg=$("$LAKE" resident config) || fail "lake resident config exited with $?"
  for l in 'LAKE_RESIDENT_MEMORY_SHARE= (default)' 'LAKE_RESIDENT_GUARD_PERCENT=75 (default)' \
    'LAKE_RESIDENT_MEMORY_MARGIN=1073741824 (default)'; do
    grep -qxF "$l" <<<"$cfg" || fail "lake resident config lacks the line '$l': $cfg"
  done
  process_on || return 0
  mem_case "defaultShare default" "$BASE" "$LIMIT_V1" "$ON8 and .memory.guardLine - .memory.share >= 1073741824"
  mem_case "defaultShare share-setting" "$BASE" "$LIMIT_V1" \
    ".memory.on == true and .memory.guardLine == $GUARD8 and .memory.share == 4294967296" LAKE_RESIDENT_MEMORY_SHARE=50
  mem_case "defaultShare guard-setting" "$BASE" "$LIMIT_V1" \
    ".memory.on == true and .memory.guardLine == 4294967296 and .memory.share == 3221225472" LAKE_RESIDENT_GUARD_PERCENT=50
  mem_case "defaultShare margin-setting" "$BASE" "$LIMIT_V1" \
    ".memory.on == true and .memory.guardLine == $GUARD8 and .memory.share == 4294967296" LAKE_RESIDENT_MEMORY_MARGIN=2147483648
}

case_idleCross() {
  process_on || return 0
  local mi=$WORK/meminfo.idle p kb t0
  cp "$BASE" "$mi"
  mem_case idleCross "$mi" "$LIMIT_V1" '.memory.on == true'
  p=$MC_PID
  # Three steps of 256 MiB that stay below the share, each held 1.2 s (at least two reads), then the step that passes
  # it by 2 MiB.
  for kb in $((SHARE8_KB - 3 * STEP_KB + 2048)) $((SHARE8_KB - 2 * STEP_KB + 2048)) $((SHARE8_KB - STEP_KB + 2048)); do
    set_meminfo "$mi" AnonPages "$kb"
    stays_alive "$p" 1200 "AnonPages $kb kB, below the share"
  done
  set_meminfo "$mi" AnonPages $((SHARE8_KB + 2048))
  t0=$(now_ms)
  gone_within "$p" "$t0" 2000
  echo "idleCross: process $p exited $GONE_MS ms after AnonPages passed the share"
  # Below the share again, the next build starts a new process.
  cp "$BASE" "$mi"
  ybuild "$mi" "$LIMIT_V1" --
  expect_ok
  expect_resident "$RB_PID"
  expect_new "$RB_PID" true
  [ "$(builder_of "$RB_PID")" != "$p" ] || fail "the build after the crossing ran in process $p"
}

case_quickCross() {
  process_on || return 0
  local mi=$WORK/meminfo.quick p t0 round
  for round in 1 2 3; do
    cp "$BASE" "$mi"
    set_meminfo "$mi" AnonPages $((SHARE8_KB - STEP_KB))
    mem_case "quickCross round $round" "$mi" "$LIMIT_V1" '.memory.on == true'
    p=$MC_PID
    stays_alive "$p" 1200 "AnonPages 256 MiB below the share"
    # 512 MiB at once: 256 MiB above the share, below the guard's line.
    set_meminfo "$mi" AnonPages $((SHARE8_KB + STEP_KB))
    t0=$(now_ms)
    gone_within "$p" "$t0" 2000
    echo "quickCross round $round: process $p exited $GONE_MS ms after AnonPages passed the share"
  done
}

# hold_a STARTED GO: `Y.A` changes, and its elaboration creates STARTED, then waits until GO exists (at most 60 s).
hold_a() {
  cat > "$WORK/y/Y/A.lean" <<EOF
module

/-! A module of the residentYield test package; its compile waits for the test. -/

#eval show IO Unit from do
  IO.FS.writeFile "$1" ""
  for _ in [0:1200] do
    if ← System.FilePath.pathExists "$2" then return
    IO.sleep 50

public section

def A.v : Nat := 2
EOF
}

# norm_out FILE: FILE without job times, with each job's position `[2/8]` as `[_/8]`, its lines sorted: jobs that run at
# once finish in any order, in either build
norm_out() {
  sed -E -e 's/ \(([0-9]+ms|[0-9]+\.[0-9]s|[0-9]+s)\)$//' -e 's/\[[0-9]+\/([0-9]+)\]/[_\/\1]/g' "$1" | LC_ALL=C sort
}

case_buildCross() {
  echo "== buildCross"
  local mi=$WORK/meminfo.build started=$WORK/bc.started go=$WORK/bc.go p="" c cout rout m
  stop_residents
  rm -f "$started" "$go"
  cp "$BASE" "$mi"
  ybuild "$mi" "$LIMIT_V1" --
  expect_ok
  expect_resident "$RB_PID"
  if process_on; then
    expect_new "$RB_PID" true
    p=$(builder_of "$RB_PID")
  fi
  hold_a "$started" "$go"
  # The reference's tree: a copy in the same state.
  rm -rf "$WORK/yref"
  cp -a "$WORK/y" "$WORK/yref"
  cd "$WORK/y"
  rbuild_bg LAKE_RESIDENT_MEMINFO="$mi" LAKE_RESIDENT_MEMLIMIT="$LIMIT_V1" --
  c=$RB_PID cout=$RB_OUT
  cd "$WORK"
  wait_file "$started" 60 || fail "the build did not reach its held module within 60 s"
  if process_on; then
    set_meminfo "$mi" AnonPages $((SHARE8_KB + STEP_KB))
    stays_alive "$p" 1500 "a build, with AnonPages above the share"
    kill -0 "$c" 2>/dev/null || fail "the build ended before the test let its module go"
  fi
  touch "$go"
  await_client "$c" 60
  expect_ok
  expect_resident "$c"
  [ "$(rfield "$c" exit)" = 0 ] || fail "client $c: want exit 0; line: $(rline "$c")"
  if process_on; then
    [ "$(builder_of "$c")" = "$p" ] || fail "the build did not run in process $p"
    gone_within "$p" "$(now_ms)" 2000
    echo "buildCross: process $p exited $GONE_MS ms after its client"
  fi
  # The reference build: the first build of a new process in the copy, with AnonPages below the share.
  cp "$BASE" "$mi"
  cd "$WORK/yref"
  rbuild LAKE_RESIDENT_MEMINFO="$mi" LAKE_RESIDENT_MEMLIMIT="$LIMIT_V1" LAKE_RESIDENT_POD_MAX=2 --
  rout=$RB_OUT
  cd "$WORK"
  expect_ok
  expect_resident "$RB_PID"
  if process_on; then expect_new "$RB_PID" true; fi
  norm_out "$cout" > "$WORK/bc.out"
  norm_out "$rout" > "$WORK/bc-ref.out"
  diff -u "$WORK/bc-ref.out" "$WORK/bc.out" || fail "the build's output differs from the reference build's"
  match_text 'Built Y.A' "$WORK/bc.out"
  for m in Y/A Y/B Y; do
    cmp "$WORK/yref/.lake/build/lib/lean/$m.olean" "$WORK/y/.lake/build/lib/lean/$m.olean" ||
      fail "$m.olean differs from the reference build's"
  done
}

case_reader
case_defaultShare
case_idleCross
case_quickCross
case_buildCross

resident_end
