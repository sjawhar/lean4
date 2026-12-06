#!/usr/bin/env bash
source ../common.sh
source ../resident-lib.sh

# The resident Lake processes of one directory (one pod) number at most `LAKE_RESIDENT_POD_MAX` (S8, D1; the plan's
# "The pod's number of processes"). Each case is a row of the plan's state table or of its test rows:
# - idleLongest: a client of another workspace that finds the number reached stops the process idle longest (the one
#   whose last build ended first, not the one that started first) and starts its own.
# - busy: where no process of the directory is idle, a client of another workspace builds as today
#   (`reason: pod-busy`) and stops nothing.
# - otherBuildStops: a client of another Lake build (a copy of the executable at another path) reads the record of the
#   first one's idle process and stops it; the first one then stops the copy's process in the same way.
# - simultaneous: 10 pairs of clients of two workspaces, started at once after a barrier with no process running,
#   leave at most one process each time.
# - podMax2: `LAKE_RESIDENT_POD_MAX=2` keeps the processes of two workspaces; without it, `lake resident config`
#   gives 1, from `default`.
# With the process off (`LAKE_RESIDENT=0` in the run), the builds of idleLongest and simultaneous run and log
# `reason: off`, and `lake resident config` is read; the cases about live processes do not run.

./clean.sh

if [ "$UNAME" != Linux ]; then
  echo "residentPod runs on Linux only: the resident process and this test read /proc"
  exit 0
fi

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

LAKE_EXE=$(readlink -f "$(command -v "$LAKE")")

# The test sets each setting it depends on. The run's `LAKE_RESIDENT_POD_MAX` (c-suites sets 24) is removed, so the
# default (1) applies. The idle period outlasts every case, so that no process exits on its own during one (the trap
# stops them). The limit file does not exist, so the reading of the pod's memory is off and the host's memory ends no
# process here (residentYield tests that reading).
unset LAKE_RESIDENT_POD_MAX
export LAKE_RESIDENT_IDLE=300
export LAKE_ARTIFACT_CACHE=false

mkdir -p work && cd work
WORK=$PWD
export LAKE_RESIDENT_MEMLIMIT="$WORK/no-limit"

process_on() { [ "$RESIDENT_OFF" = 0 ]; }

# alive PID: the process runs and is not a zombie.
alive() {
  local s
  s=$(cat "/proc/$1/stat" 2>/dev/null) || return 1
  s=${s##*) }
  [ "${s%% *}" != Z ]
}

# The pids of the running resident processes of this test's directory, found from /proc rather than from the records:
# each process whose arguments are `<lake> resident serve ...` and whose environment holds this `LAKE_RESIDENT_DIR`.
resident_procs() {
  local d envs argv
  for d in /proc/[0-9]*; do
    { mapfile -d '' -t argv < "$d/cmdline"; } 2>/dev/null || continue
    [ "${argv[1]:-}" = resident ] && [ "${argv[2]:-}" = serve ] || continue
    envs=$(tr '\0' '\n' 2>/dev/null < "$d/environ") || continue
    grep -qxF "LAKE_RESIDENT_DIR=$LAKE_RESIDENT_DIR" <<<"$envs" || continue
    alive "${d#/proc/}" || continue
    echo "${d#/proc/}"
  done
  return 0
}

# procs_are [PID...]: the running resident processes of the directory are exactly these.
procs_are() {
  local want="" got
  [ $# -eq 0 ] || want=$(printf '%s\n' "$@" | sort -n | tr '\n' ' ')
  got=$(resident_procs | sort -n | tr '\n' ' ')
  [ "$got" = "$want" ] || fail "resident processes: want [${want% }], got [${got% }]"
}

# wait_no_procs: waits up to 5 s until no resident process of the directory runs.
wait_no_procs() {
  for _ in $(seq 50); do
    [ -z "$(resident_procs)" ] && return 0
    sleep 0.1
  done
  fail "resident processes still run: $(resident_procs | tr '\n' ' ')"
}

# The record (`<id>.json`) whose `pid` is PID, or nothing.
record_of() {
  local f
  for f in "$LAKE_RESIDENT_DIR"/*.json; do
    [ -f "$f" ] || continue
    jq -c --argjson p "$1" 'select(.pid == $p)' "$f" 2>/dev/null || true
  done | tail -n 1
}

# rec_has_exe PID EXE: the record of process PID names EXE (a real path) among the files of its Lake build.
rec_has_exe() {
  local rec
  rec=$(record_of "$1")
  [ -n "$rec" ] || fail "no record of process $1"
  jq -e --arg e "$2" 'any(.lakeBuild[]; .path == $e)' <<<"$rec" >/dev/null ||
    fail "the record of process $1 does not name $2: $(jq -c '[.lakeBuild[].path]' <<<"$rec")"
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

# inb DIR [NAME=VALUE ...] -- [ARGS]: `rbuild` with DIR as the current directory.
inb() {
  local d=$1
  shift
  cd "$WORK/$d"
  rbuild "$@"
  cd "$WORK"
}

expect_ok() {
  [ "$RB_EXIT" = 0 ] || { cat "$RB_OUT"; fail "the build of client $RB_PID exited with $RB_EXIT"; }
}

expect_new() {
  [ "$(rfield "$1" newProcess)" = "$2" ] || fail "client $1: want newProcess $2; line: $(rline "$1")"
}

# mkpkg DIR NAME: a package whose library NAME has the one module NAME.
mkpkg() {
  mkdir -p "$WORK/$1"
  printf 'name = "%s"\ndefaultTargets = ["%s"]\n\n[[lean_lib]]\nname = "%s"\n' "$2" "$2" "$2" > "$WORK/$1/lakefile.toml"
  printf 'module\n\n/-! The module of a package of the residentPod test. -/\n\ndef %s.v : Nat := 1\n' "$2" > "$WORK/$1/$2.lean"
}

# hold_module DIR NAME STARTED GO: module NAME of package DIR changes, and its elaboration creates STARTED, then waits
# until GO exists (at most 60 s).
hold_module() {
  cat > "$WORK/$1/$2.lean" <<EOF
module

/-! The module of a package of the residentPod test; its compile waits for the test. -/

#eval show IO Unit from do
  IO.FS.writeFile "$3" ""
  for _ in [0:1200] do
    if ← System.FilePath.pathExists "$4" then return
    IO.sleep 50
def $2.v : Nat := 2
EOF
}

# mklake_copy DEST: a copy of the Lake executable at another path, so another Lake build. DEST/bin/lake is a copy of
# the file; each other entry of its install prefix, and of its `bin`, is a symbolic link to the original's, so the copy
# finds the same Lean.
mklake_copy() {
  local bin prefix e
  bin=$(dirname "$LAKE_EXE")
  prefix=$(dirname "$bin")
  mkdir -p "$1/bin"
  for e in "$prefix"/*; do [ "$e" = "$bin" ] || ln -s "$e" "$1/"; done
  for e in "$bin"/*; do [ "$e" = "$LAKE_EXE" ] || [ "$(basename "$e")" = lake ] || ln -s "$e" "$1/bin/"; done
  cp "$LAKE_EXE" "$1/bin/lake"
}

case_idleLongest() {
  echo "== idleLongest"
  local pa pb pc
  mkpkg il-a Ila
  mkpkg il-b Ilb
  mkpkg il-c Ilc
  stop_residents
  inb il-a --
  expect_ok
  expect_resident "$RB_PID"
  if process_on; then expect_new "$RB_PID" true; pa=$(builder_of "$RB_PID"); fi
  inb il-b --
  expect_ok
  expect_resident "$RB_PID"
  process_on || return 0
  expect_new "$RB_PID" true
  pb=$(builder_of "$RB_PID")
  [ "$pb" != "$pa" ] || fail "il-b's build ran in il-a's process $pa"
  procs_are "$pb"

  # With room for two, a third workspace's client stops the process idle longest: il-a's process started first but
  # ran the last build, so il-b's goes.
  stop_residents
  inb il-a LAKE_RESIDENT_POD_MAX=2 --
  expect_ok
  expect_resident "$RB_PID"
  expect_new "$RB_PID" true
  pa=$(builder_of "$RB_PID")
  inb il-b LAKE_RESIDENT_POD_MAX=2 --
  expect_ok
  expect_resident "$RB_PID"
  expect_new "$RB_PID" true
  pb=$(builder_of "$RB_PID")
  procs_are "$pa" "$pb"
  inb il-a LAKE_RESIDENT_POD_MAX=2 --
  expect_ok
  expect_resident "$RB_PID"
  expect_new "$RB_PID" false
  [ "$(builder_of "$RB_PID")" = "$pa" ] || fail "il-a's second build did not run in its process $pa"
  inb il-c LAKE_RESIDENT_POD_MAX=2 --
  expect_ok
  expect_resident "$RB_PID"
  expect_new "$RB_PID" true
  pc=$(builder_of "$RB_PID")
  procs_are "$pa" "$pc"
}

case_podMax2() {
  echo "== podMax2"
  local cfg pa pb
  cfg=$("$LAKE" resident config) || fail "lake resident config exited with $?"
  grep -qxF 'LAKE_RESIDENT_POD_MAX=1 (default)' <<<"$cfg" || fail "lake resident config, no setting: $cfg"
  cfg=$(LAKE_RESIDENT_POD_MAX=2 "$LAKE" resident config) || fail "lake resident config exited with $?"
  grep -qxF 'LAKE_RESIDENT_POD_MAX=2 (environment)' <<<"$cfg" || fail "lake resident config, POD_MAX=2: $cfg"
  process_on || return 0
  mkpkg pm-a Pma
  mkpkg pm-b Pmb
  stop_residents
  inb pm-a LAKE_RESIDENT_POD_MAX=2 --
  expect_ok
  expect_resident "$RB_PID"
  expect_new "$RB_PID" true
  pa=$(builder_of "$RB_PID")
  inb pm-b LAKE_RESIDENT_POD_MAX=2 --
  expect_ok
  expect_resident "$RB_PID"
  expect_new "$RB_PID" true
  pb=$(builder_of "$RB_PID")
  [ "$pb" != "$pa" ] || fail "pm-b's build ran in pm-a's process $pa"
  procs_are "$pa" "$pb"
  inb pm-a LAKE_RESIDENT_POD_MAX=2 --
  expect_ok
  expect_new "$RB_PID" false
  [ "$(builder_of "$RB_PID")" = "$pa" ] || fail "pm-a's second build did not run in its process $pa"
  inb pm-b LAKE_RESIDENT_POD_MAX=2 --
  expect_ok
  expect_new "$RB_PID" false
  [ "$(builder_of "$RB_PID")" = "$pb" ] || fail "pm-b's second build did not run in its process $pb"
  procs_are "$pa" "$pb"
}

case_busy() {
  process_on || return 0
  echo "== busy"
  local pa ca caout cb
  mkpkg bu-a Bua
  mkpkg bu-b Bub
  stop_residents
  inb bu-a --
  expect_ok
  expect_resident "$RB_PID"
  pa=$(builder_of "$RB_PID")
  hold_module bu-a Bua "$WORK/bu.started" "$WORK/bu.go"
  cd "$WORK/bu-a"
  rbuild_bg --
  ca=$RB_PID caout=$RB_OUT
  cd "$WORK"
  wait_file "$WORK/bu.started" 60 || fail "bu-a's build did not reach its held module within 60 s"
  # bu-a's process runs a build, so bu-b's client builds as today, at once, and stops nothing.
  cd "$WORK/bu-b"
  rbuild_bg --
  cb=$RB_PID
  cd "$WORK"
  await_client "$cb" 60
  expect_ok
  match_text 'Built Bub' "$RB_OUT"
  expect_local "$cb" pod-busy
  [ "$(builder_of "$cb")" = "$cb" ] || fail "client $cb: want its own pid as builderPid; line: $(rline "$cb")"
  kill -0 "$ca" 2>/dev/null || fail "bu-a's build ended before the test let its module go"
  procs_are "$pa"
  touch "$WORK/bu.go"
  await_client "$ca" 60
  RB_PID=$ca RB_OUT=$caout
  expect_ok
  expect_resident "$ca"
  [ "$(builder_of "$ca")" = "$pa" ] || fail "bu-a's build did not run in its process $pa"
  procs_are "$pa"
}

case_otherBuildStops() {
  process_on || return 0
  echo "== otherBuildStops"
  local lake2 exe2 pa pb lake1=$LAKE
  mklake_copy "$WORK/lake-copy"
  lake2=$WORK/lake-copy/bin/lake
  exe2=$(readlink -f "$lake2")
  mkpkg ob-a Oba
  mkpkg ob-b Obb
  stop_residents
  inb ob-a --
  expect_ok
  expect_resident "$RB_PID"
  expect_new "$RB_PID" true
  pa=$(builder_of "$RB_PID")
  rec_has_exe "$pa" "$LAKE_EXE"
  LAKE=$lake2
  inb ob-b --
  LAKE=$lake1
  expect_ok
  expect_resident "$RB_PID"
  expect_new "$RB_PID" true
  pb=$(builder_of "$RB_PID")
  [ "$pb" != "$pa" ] || fail "the copy's build ran in the first Lake build's process $pa"
  procs_are "$pb"
  rec_has_exe "$pb" "$exe2"
  # The first Lake build reads the copy's record in turn.
  inb ob-a --
  expect_ok
  expect_resident "$RB_PID"
  expect_new "$RB_PID" true
  pa=$(builder_of "$RB_PID")
  procs_are "$pa"
  rec_has_exe "$pa" "$LAKE_EXE"
}

# start_at_barrier DIR BARRIER: starts `lake build` in DIR once BARRIER exists (polled every 10 ms, at most 30 s);
# sets SB_PID (the client's pid: the subshell execs `lake`) and SB_OUT.
start_at_barrier() {
  SB_OUT=$(mktemp "$RBUILDS/out.XXXXXX")
  (
    cd "$WORK/$1"
    for _ in $(seq 3000); do
      [ -e "$2" ] && break
      sleep 0.01
    done
    exec "$LAKE" build
  ) > "$SB_OUT" 2>&1 &
  SB_PID=$!
}

# The line of a client of a simultaneous pair: run by a resident process, or built as today for `pod-busy`.
pair_line_ok() {
  local h r
  if ! process_on; then expect_resident "$1"; return 0; fi
  h=$(rfield "$1" handled) r=$(rfield "$1" reason)
  [ "$h" = resident ] || { [ "$h" = local ] && [ "$r" = pod-busy ]; } ||
    fail "client $1: want handled resident, or local with reason pod-busy; line: $(rline "$1")"
}

case_simultaneous() {
  echo "== simultaneous"
  local round bar pa pb oa ob ea eb procs
  mkpkg si-a Sia
  mkpkg si-b Sib
  for round in $(seq 10); do
    stop_residents
    wait_no_procs
    bar=$WORK/barrier.$round
    start_at_barrier si-a "$bar"
    pa=$SB_PID oa=$SB_OUT
    start_at_barrier si-b "$bar"
    pb=$SB_PID ob=$SB_OUT
    touch "$bar"
    await_client "$pa" 120
    ea=$RB_EXIT
    await_client "$pb" 120
    eb=$RB_EXIT
    [ "$ea" = 0 ] || { cat "$oa"; fail "round $round: si-a's build exited with $ea"; }
    [ "$eb" = 0 ] || { cat "$ob"; fail "round $round: si-b's build exited with $eb"; }
    pair_line_ok "$pa"
    pair_line_ok "$pb"
    procs=$(resident_procs | tr '\n' ' ')
    echo "round $round: si-a $(rfield "$pa" handled) $(rfield "$pa" reason), si-b $(rfield "$pb" handled) $(rfield "$pb" reason); resident processes: [${procs% }]"
    [ "$(wc -w <<<"$procs")" -le 1 ] || fail "round $round: more than one resident process: ${procs% }"
    process_on || procs_are
  done
}

case_idleLongest
case_podMax2
case_busy
case_otherBuildStops
case_simultaneous

resident_end
