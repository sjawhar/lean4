#!/usr/bin/env bash
source ../common.sh
source ../resident-lib.sh

# The resident Lake processes of one pod directory (`LAKE_RESIDENT_POD_DIR`: its `pod.lock` and its registry
# `pod/<id>.json`) occupy at most `LAKE_RESIDENT_POD_MAX` slots, whatever `LAKE_RESIDENT_DIR` each client names. The
# cases, with the admission phase (and the process's activity) that each covers in parentheses:
# - idleLongest: a client of another workspace that finds the number reached stops the process idle longest (the one
#   that went idle first, not the one that started first) and starts its own.
# - busy: where no process of the pod is idle, a client of another workspace builds in its own process
#   (`reason: pod-busy`) and stops nothing.
# - otherBuildStops: a client of another Lake build (a copy of the executable at another path) reads the record of the
#   first one's idle process and stops it; the first one then stops the copy's process in the same way.
# - simultaneous: 10 pairs of clients of two workspaces, started at once after a barrier with no process running,
#   leave at most one process each time.
# - podMax2: `LAKE_RESIDENT_POD_MAX=2` keeps the processes of two workspaces; without it, `lake resident config`
#   gives 1, from `default`.
# - podDirDefault: with `LAKE_RESIDENT_POD_DIR` unset, `lake resident config` gives the uid's default pod directory,
#   from `default`, whatever `LAKE_RESIDENT_DIR`, `XDG_RUNTIME_DIR` and `TMPDIR` say; set, even to that path, it gives
#   `environment`.
# - differentDirectoriesIdle: a client of another workspace and another `LAKE_RESIDENT_DIR` at the limit stops the idle
#   process, and its own starts only after that one's exit and lock release (admitted idle).
# - differentDirectoriesBusy: the same client, where the process builds, builds in its own process
#   (`reason: pod-busy`) and the build goes on (admitted building).
# - differentDirectories: 10 barrier pairs of clients of two workspaces with two `LAKE_RESIDENT_DIR` values and one pod
#   directory: each client is resident or `pod-busy`, and at most one process survives each pair (a replaced idle
#   victim has exited).
# - reservationBusy: a reservation whose process has not written its first record yet occupies the slot until its
#   stored deadline: clients of other workspaces, with the same or another `LAKE_RESIDENT_DIR`, build in their own
#   process (`reason: pod-busy`), also one whose own start timeout the reservation's age passed (reserved).
# - idleStopRace: a SIGTERM to a process whose accepted build runs ends no build, nor does a second one (it ends the
#   process after the build);
#   a client that read the victim as idle, marked it `retiring` and stopped it, keeps its slot once the victim proves
#   busy, and builds in its own process (`reason: pod-busy`) (retiring).
# - privateDirGone: a process whose private directory disappears exits and leaves its pod entry, which the next client
#   reaps by the registered identities; a live process whose private files are gone keeps its slot (admitted).
# - lockInode: `pod.lock` keeps its inode, and is never unlinked, across admissions.
# - podDirIsolation: two pod directories that the test selects each keep their own idle process at limit 1, and work in
#   one does not stop the other's process.
# - privateDirs: a private directory or a pod directory of mode 0777, or a link to a directory of the user's of mode
#   0700 as either, is not used: the client builds in its own process (`reason: dir-not-covered`) and writes nothing
#   there.
# - privateDirSwap: a private directory or a pod directory that is a link to a directory of the user's of mode 0700 when
#   the client reads its real path, and a directory of its own once the client checks it (`RealpathSwap.c`, preloaded,
#   swaps the two inside `realpath`): the client uses the directory that it checked and writes nothing in the link's
#   target.
# - statusPodDir: `lake resident status` with a pod directory of mode 0777, or a link to a private directory of the
#   user's, that holds an entry of this workspace and Lake build under the id of its live process (whose cookie
#   exists), with a record that names a listener's port: the command reads no entry there and connects to no port; it
#   prints nothing and exits 1.
# `PRIV_B`, the second private directory of the differentDirectories* and reservationBusy cases, is the pod directory
# itself, so each pod entry is checked to locate the record in the right private directory and to hold no secret, and
# the registry, where the two directories coincide, to lie in its `pod` subdirectory alone. With the process off
# (`LAKE_RESIDENT=0` in the run), each case's builds run and log `reason: off`, and `lake resident config` is read; the
# cases about live processes do not run, and `resident_end` checks that no tracked directory holds a record.
# A process's record reads `idle` only once the process has freed what its last build held, which it does after that
# build's `exit` frame: before a client that must stop an idle process, a case waits for that (`wait_idle`).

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

# The test sets each setting it depends on. The run's `LAKE_RESIDENT_POD_MAX` (a suite may set 24) is removed, so the
# default (1) applies. The idle period outlasts every case, so that no process exits on its own during one (the trap
# stops them). The limit file does not exist, so the reading of the pod's memory is off and the host's memory ends no
# process here (residentYield tests that reading).
unset LAKE_RESIDENT_POD_MAX
export LAKE_RESIDENT_IDLE=300
export LAKE_ARTIFACT_CACHE=false

mkdir -p work && cd work
WORK=$PWD
export LAKE_RESIDENT_MEMLIMIT="$WORK/no-limit"

# The second private directory of the differentDirectories* and reservationBusy cases: the pod directory itself (the
# selectable directories coincide).
PRIV_B=$LAKE_RESIDENT_POD_DIR
resident_track_dir "$PRIV_B"

# procs_in POD [PID...]: the running resident processes of pod POD are exactly these.
procs_in() {
  local pod=$1 want="" got
  shift
  [ $# -eq 0 ] || want=$(printf '%s\n' "$@" | sort -n | tr '\n' ' ')
  got=$(resident_serve_procs "$pod" | sort -n | tr '\n' ' ')
  [ "$got" = "$want" ] || fail "resident processes of $pod: want [${want% }], got [${got% }]"
}

# procs_are [PID...]: the running resident processes of the test's pod are exactly these.
procs_are() { procs_in "$LAKE_RESIDENT_POD_DIR" "$@"; }

# wait_no_procs: waits up to 5 s until no resident process of the pod runs.
wait_no_procs() {
  for _ in $(seq 50); do
    [ -z "$(resident_serve_procs)" ] && return 0
    sleep 0.1
  done
  fail "resident processes still run: $(resident_serve_procs | tr '\n' ' ')"
}

# rec_has_exe PID EXE: the record of process PID names EXE (a real path) among the files of its Lake build.
rec_has_exe() {
  local rec
  rec=$(resident_record_json "$1") || fail "no record of process $1"
  jq -e --arg e "$2" 'any(.lakeBuild[]; .path == $e)' <<<"$rec" >/dev/null ||
    fail "the record of process $1 does not name $2: $(jq -c '[.lakeBuild[].path]' <<<"$rec")"
}

# id_in PID DIR: the id of process PID's record in private directory DIR; fails (on stderr, so that `id=$(id_in ...)`
# shows it) where none names it.
id_in() { resident_id_of "$1" "$2" || { echo "FAIL: no record in $2 names the process $1" >&2; return 1; }; }

# expect_phase POD ID PHASE: the pod entry ID of pod POD has admission phase PHASE.
expect_phase() {
  [ "$(pod_phase "$1/pod/$2.json")" = "$3" ] ||
    fail "the pod entry $1/pod/$2.json: want phase $3; entry: $(cat "$1/pod/$2.json" 2>/dev/null)"
}

# entry_gone POD ID DIR: the registry, the private files and the secret of process ID are gone, so its slot was freed
# after its exit.
entry_gone() {
  [ ! -e "$1/pod/$2.json" ] || fail "the pod entry $1/pod/$2.json of a replaced process remains: $(cat "$1/pod/$2.json")"
  [ ! -e "$3/$2.json" ] || fail "the record $3/$2.json of a replaced process remains"
  if [ -e "$3/$2.lock" ] && lock_held "$3/$2.lock"; then fail "the lock $3/$2.lock of a replaced process is held"; fi
  [ ! -e "$(resident_secret "$2")" ] || fail "the secret of the replaced process $2 remains"
}

# rec_set_state FILE FROM TO: where the private record FILE has `state` FROM, writes TO in its place, in the same file
# (so its inode, which the process may check, stays).
rec_set_state() {
  local j
  j=$(jq -c --arg from "$2" --arg to "$3" 'if .state == $from then .state = $to else . end' "$1") ||
    fail "cannot read the record $1"
  printf '%s\n' "$j" > "$1"
}

# inb DIR [NAME=VALUE ...] -- [ARGS]: `rbuild` with DIR as the current directory.
inb() {
  local d=$1
  shift
  cd "$WORK/$d"
  rbuild "$@"
  cd "$WORK"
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
  want_exit 0
  expect_resident "$RB_PID"
  if resident_on; then expect_new "$RB_PID" true; pa=$(builder_of "$RB_PID"); wait_idle "$pa"; fi
  inb il-b --
  want_exit 0
  expect_resident "$RB_PID"
  resident_on || return 0
  expect_new "$RB_PID" true
  pb=$(builder_of "$RB_PID")
  [ "$pb" != "$pa" ] || fail "il-b's build ran in il-a's process $pa"
  procs_are "$pb"

  # With room for two, a third workspace's client stops the process idle longest: il-a's process started first but
  # went idle last, so il-b's goes. A process goes idle only once it has freed what its build held, so the case waits
  # for il-b's to be idle before il-a's second build.
  stop_residents
  inb il-a LAKE_RESIDENT_POD_MAX=2 --
  want_exit 0
  expect_resident "$RB_PID"
  expect_new "$RB_PID" true
  pa=$(builder_of "$RB_PID")
  inb il-b LAKE_RESIDENT_POD_MAX=2 --
  want_exit 0
  expect_resident "$RB_PID"
  expect_new "$RB_PID" true
  pb=$(builder_of "$RB_PID")
  procs_are "$pa" "$pb"
  wait_idle "$pb"
  inb il-a LAKE_RESIDENT_POD_MAX=2 --
  want_exit 0
  expect_resident "$RB_PID"
  expect_new "$RB_PID" false
  [ "$(builder_of "$RB_PID")" = "$pa" ] || fail "il-a's second build did not run in its process $pa"
  wait_idle "$pa"
  inb il-c LAKE_RESIDENT_POD_MAX=2 --
  want_exit 0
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
  resident_on || return 0
  mkpkg pm-a Pma
  mkpkg pm-b Pmb
  stop_residents
  inb pm-a LAKE_RESIDENT_POD_MAX=2 --
  want_exit 0
  expect_resident "$RB_PID"
  expect_new "$RB_PID" true
  pa=$(builder_of "$RB_PID")
  inb pm-b LAKE_RESIDENT_POD_MAX=2 --
  want_exit 0
  expect_resident "$RB_PID"
  expect_new "$RB_PID" true
  pb=$(builder_of "$RB_PID")
  [ "$pb" != "$pa" ] || fail "pm-b's build ran in pm-a's process $pa"
  procs_are "$pa" "$pb"
  inb pm-a LAKE_RESIDENT_POD_MAX=2 --
  want_exit 0
  expect_new "$RB_PID" false
  [ "$(builder_of "$RB_PID")" = "$pa" ] || fail "pm-a's second build did not run in its process $pa"
  inb pm-b LAKE_RESIDENT_POD_MAX=2 --
  want_exit 0
  expect_new "$RB_PID" false
  [ "$(builder_of "$RB_PID")" = "$pb" ] || fail "pm-b's second build did not run in its process $pb"
  procs_are "$pa" "$pb"
}

case_busy() {
  resident_on || return 0
  echo "== busy"
  local pa ca caout cb
  mkpkg bu-a Bua
  mkpkg bu-b Bub
  stop_residents
  inb bu-a --
  want_exit 0
  expect_resident "$RB_PID"
  pa=$(builder_of "$RB_PID")
  hold_module bu-a Bua "$WORK/bu.started" "$WORK/bu.go"
  cd "$WORK/bu-a"
  rbuild_bg --
  ca=$RB_PID caout=$RB_OUT
  cd "$WORK"
  wait_file "$WORK/bu.started" 60 || fail "bu-a's build did not reach its held module within 60 s"
  # bu-a's process runs a build, so bu-b's client builds in its own process, at once, and stops nothing.
  cd "$WORK/bu-b"
  rbuild_bg --
  cb=$RB_PID
  cd "$WORK"
  await_client "$cb" 60
  want_exit 0
  match_text 'Built Bub' "$RB_OUT"
  expect_local "$cb" pod-busy
  [ "$(builder_of "$cb")" = "$cb" ] || fail "client $cb: want its own pid as builderPid; line: $(rline "$cb")"
  kill -0 "$ca" 2>/dev/null || fail "bu-a's build ended before the test let its module go"
  procs_are "$pa"
  touch "$WORK/bu.go"
  await_client "$ca" 60
  RB_PID=$ca RB_OUT=$caout
  want_exit 0
  expect_resident "$ca"
  [ "$(builder_of "$ca")" = "$pa" ] || fail "bu-a's build did not run in its process $pa"
  procs_are "$pa"
}

case_otherBuildStops() {
  resident_on || return 0
  echo "== otherBuildStops"
  local lake2 exe2 pa pb lake1=$LAKE
  mklake_copy "$WORK/lake-copy"
  lake2=$WORK/lake-copy/bin/lake
  exe2=$(readlink -f "$lake2")
  mkpkg ob-a Oba
  mkpkg ob-b Obb
  stop_residents
  inb ob-a --
  want_exit 0
  expect_resident "$RB_PID"
  expect_new "$RB_PID" true
  pa=$(builder_of "$RB_PID")
  rec_has_exe "$pa" "$LAKE_EXE"
  wait_idle "$pa"
  LAKE=$lake2
  inb ob-b --
  LAKE=$lake1
  want_exit 0
  expect_resident "$RB_PID"
  expect_new "$RB_PID" true
  pb=$(builder_of "$RB_PID")
  [ "$pb" != "$pa" ] || fail "the copy's build ran in the first Lake build's process $pa"
  procs_are "$pb"
  rec_has_exe "$pb" "$exe2"
  wait_idle "$pb"
  # The first Lake build reads the copy's record in turn.
  inb ob-a --
  want_exit 0
  expect_resident "$RB_PID"
  expect_new "$RB_PID" true
  pa=$(builder_of "$RB_PID")
  procs_are "$pa"
  rec_has_exe "$pa" "$LAKE_EXE"
}

# start_at_barrier DIR BARRIER [NAME=VALUE...]: starts `lake build` in DIR, with the given environment, once BARRIER
# exists (polled every 10 ms, at most 30 s); sets SB_PID (the client's pid: the subshell execs `env`, which execs
# `lake`) and SB_OUT.
start_at_barrier() {
  local d=$1 bar=$2
  shift 2
  SB_OUT=$(mktemp "$RBUILDS/out.XXXXXX")
  (
    cd "$WORK/$d"
    for _ in $(seq 3000); do
      [ -e "$bar" ] && break
      sleep 0.01
    done
    exec env "$@" "$LAKE" build
  ) > "$SB_OUT" 2>&1 &
  SB_PID=$!
}

# The line of a client of a simultaneous pair: run by a resident process, or built in its own process for `pod-busy`.
pair_line_ok() {
  local h r
  if ! resident_on; then expect_resident "$1"; return 0; fi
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
    procs=$(resident_serve_procs | tr '\n' ' ')
    echo "round $round: si-a $(rfield "$pa" handled) $(rfield "$pa" reason), si-b $(rfield "$pb" handled) $(rfield "$pb" reason); resident processes: [${procs% }]"
    [ "$(wc -w <<<"$procs")" -le 1 ] || fail "round $round: more than one resident process: ${procs% }"
    resident_on || procs_are
  done
}

case_podDirDefault() {
  echo "== podDirDefault"
  local cfg default xdg tmpd before
  default=$(resident_default_root)
  mkdir -p "$RBUILDS/xdg" "$RBUILDS/tmp"
  xdg=$(cd "$RBUILDS/xdg" && pwd -P)
  tmpd=$(cd "$RBUILDS/tmp" && pwd -P)
  # The processes of earlier cases stop first, so that no exit changes the listings between them; the listings also
  # leave out the temporary name through which a process rewrites its record before a rename. A new process would add
  # its own record and lock.
  stop_residents
  before=$(ls -A "$LAKE_RESIDENT_DIR" | grep -v '\.tmp$' || true)
  # The override unset, with another private directory, XDG_RUNTIME_DIR and TMPDIR: the uid's default pod directory
  cfg=$(env -u LAKE_RESIDENT_POD_DIR XDG_RUNTIME_DIR="$xdg" TMPDIR="$tmpd" "$LAKE" resident config) ||
    fail "lake resident config exited with $?"
  grep -qxF "LAKE_RESIDENT_POD_DIR=$default (default)" <<<"$cfg" ||
    fail "lake resident config, LAKE_RESIDENT_POD_DIR unset, LAKE_RESIDENT_DIR=$LAKE_RESIDENT_DIR: $cfg"
  # The override and LAKE_RESIDENT_DIR unset: the private directory follows XDG_RUNTIME_DIR, the pod directory does not
  cfg=$(env -u LAKE_RESIDENT_POD_DIR -u LAKE_RESIDENT_DIR XDG_RUNTIME_DIR="$xdg" TMPDIR="$tmpd" "$LAKE" resident config) ||
    fail "lake resident config exited with $?"
  grep -qxF "LAKE_RESIDENT_DIR=$xdg/lake-resident (default)" <<<"$cfg" ||
    fail "lake resident config, LAKE_RESIDENT_DIR unset, XDG_RUNTIME_DIR=$xdg: $cfg"
  grep -qxF "LAKE_RESIDENT_POD_DIR=$default (default)" <<<"$cfg" ||
    fail "lake resident config, LAKE_RESIDENT_POD_DIR and LAKE_RESIDENT_DIR unset: $cfg"
  # Set, even to the default path, its source is `environment`
  cfg=$(LAKE_RESIDENT_POD_DIR=$default "$LAKE" resident config) || fail "lake resident config exited with $?"
  grep -qxF "LAKE_RESIDENT_POD_DIR=$default (environment)" <<<"$cfg" ||
    fail "lake resident config, LAKE_RESIDENT_POD_DIR set to the default: $cfg"
  cfg=$("$LAKE" resident config) || fail "lake resident config exited with $?"
  grep -qxF "LAKE_RESIDENT_POD_DIR=$(readlink -f "$LAKE_RESIDENT_POD_DIR") (environment)" <<<"$cfg" ||
    fail "lake resident config, LAKE_RESIDENT_POD_DIR=$LAKE_RESIDENT_POD_DIR: $cfg"
  # Reading the settings starts no process
  test_exp "$(ls -A "$LAKE_RESIDENT_DIR" | grep -v '\.tmp$' || true)" = "$before"
  if ls "$xdg"/lake-resident/*.json >/dev/null 2>&1; then fail "lake resident config wrote a record in $xdg/lake-resident"; fi
}

case_differentDirectoriesIdle() {
  echo "== differentDirectoriesIdle"
  local pa pb ida idb
  mkpkg di-a Dia
  mkpkg di-b Dib
  stop_residents
  inb di-a --
  want_exit 0
  expect_resident "$RB_PID"
  if ! resident_on; then
    inb di-b "LAKE_RESIDENT_DIR=$PRIV_B" --
    want_exit 0
    expect_resident "$RB_PID"
    return 0
  fi
  expect_new "$RB_PID" true
  pa=$(builder_of "$RB_PID")
  ida=$(id_in "$pa" "$LAKE_RESIDENT_DIR")
  pod_entry_ok "$LAKE_RESIDENT_POD_DIR" "$ida" "$LAKE_RESIDENT_DIR"
  expect_phase "$LAKE_RESIDENT_POD_DIR" "$ida" admitted
  wait_idle "$pa"
  # A client of another workspace and another private directory, at the limit: the idle process exits, and the new one
  # starts only after its exit (no sample of the pod's processes holds both)
  resident_watch_start
  inb di-b "LAKE_RESIDENT_DIR=$PRIV_B" --
  resident_watch_stop
  want_exit 0
  expect_resident "$RB_PID"
  expect_new "$RB_PID" true
  pb=$(builder_of "$RB_PID")
  [ "$pb" != "$pa" ] || fail "di-b's build ran in di-a's process $pa"
  procs_are "$pb"
  entry_gone "$LAKE_RESIDENT_POD_DIR" "$ida" "$LAKE_RESIDENT_DIR"
  idb=$(id_in "$pb" "$PRIV_B")
  pod_entry_ok "$LAKE_RESIDENT_POD_DIR" "$idb" "$PRIV_B"
  expect_phase "$LAKE_RESIDENT_POD_DIR" "$idb" admitted
  registry_in_pod_only "$PRIV_B"
}

case_differentDirectoriesBusy() {
  echo "== differentDirectoriesBusy"
  local pa ida ca caout cb before
  mkpkg db-a Dba
  mkpkg db-b Dbb
  stop_residents
  inb db-a --
  want_exit 0
  expect_resident "$RB_PID"
  if ! resident_on; then
    inb db-b "LAKE_RESIDENT_DIR=$PRIV_B" --
    want_exit 0
    expect_resident "$RB_PID"
    return 0
  fi
  pa=$(builder_of "$RB_PID")
  ida=$(id_in "$pa" "$LAKE_RESIDENT_DIR")
  hold_module db-a Dba "$WORK/db.started" "$WORK/db.go"
  cd "$WORK/db-a"
  rbuild_bg --
  ca=$RB_PID caout=$RB_OUT
  cd "$WORK"
  wait_file "$WORK/db.started" 60 || fail "db-a's build did not reach its held module within 60 s"
  before=$(cd "$PRIV_B" && ls -- *.json 2>/dev/null || true)
  # db-a's process runs a build: db-b's client, with another private directory, builds in its own process and stops
  # nothing
  cd "$WORK/db-b"
  rbuild_bg "LAKE_RESIDENT_DIR=$PRIV_B" --
  cb=$RB_PID
  cd "$WORK"
  await_client "$cb" 60
  want_exit 0
  match_text 'Built Dbb' "$RB_OUT"
  expect_local "$cb" pod-busy
  [ "$(builder_of "$cb")" = "$cb" ] || fail "client $cb: want its own pid as builderPid; line: $(rline "$cb")"
  kill -0 "$ca" 2>/dev/null || fail "db-a's build ended before the test let its module go"
  procs_are "$pa"
  expect_phase "$LAKE_RESIDENT_POD_DIR" "$ida" admitted
  test_exp "$(cd "$PRIV_B" && ls -- *.json 2>/dev/null || true)" = "$before"
  touch "$WORK/db.go"
  await_client "$ca" 60
  RB_PID=$ca RB_OUT=$caout
  want_exit 0
  expect_resident "$ca"
  [ "$(builder_of "$ca")" = "$pa" ] || fail "db-a's build did not run in its process $pa"
  pod_entry_ok "$LAKE_RESIDENT_POD_DIR" "$ida" "$LAKE_RESIDENT_DIR"
  procs_are "$pa"
}

# pair_survivor_ok CLIENT DIR: where the resident process that ran client CLIENT's build still runs, its pod entry
# locates its record in private directory DIR and holds no secret.
pair_survivor_ok() {
  local b id
  [ "$(rfield "$1" handled)" = resident ] || return 0
  b=$(builder_of "$1")
  proc_alive "$b" || return 0
  id=$(id_in "$b" "$2")
  pod_entry_ok "$LAKE_RESIDENT_POD_DIR" "$id" "$2"
}

case_differentDirectories() {
  echo "== differentDirectories"
  local round bar pa pb oa ob ea eb procs ba bb
  mkpkg dd-a Dda
  mkpkg dd-b Ddb
  for round in $(seq 10); do
    stop_residents
    wait_no_procs
    bar=$WORK/dd-barrier.$round
    start_at_barrier dd-a "$bar"
    pa=$SB_PID oa=$SB_OUT
    start_at_barrier dd-b "$bar" "LAKE_RESIDENT_DIR=$PRIV_B"
    pb=$SB_PID ob=$SB_OUT
    touch "$bar"
    await_client "$pa" 120
    ea=$RB_EXIT
    await_client "$pb" 120
    eb=$RB_EXIT
    [ "$ea" = 0 ] || { cat "$oa"; fail "round $round: dd-a's build exited with $ea"; }
    [ "$eb" = 0 ] || { cat "$ob"; fail "round $round: dd-b's build exited with $eb"; }
    pair_line_ok "$pa"
    pair_line_ok "$pb"
    procs=$(resident_serve_procs | tr '\n' ' ')
    echo "round $round: dd-a $(rfield "$pa" handled) $(rfield "$pa" reason), dd-b $(rfield "$pb" handled) $(rfield "$pb" reason); resident processes: [${procs% }]"
    [ "$(wc -w <<<"$procs")" -le 1 ] || fail "round $round: more than one resident process: ${procs% }"
    if ! resident_on; then
      procs_are
      continue
    fi
    # Two resident results are a replacement: one client stopped the other's idle process, which has exited
    if [ "$(rfield "$pa" handled)" = resident ] && [ "$(rfield "$pb" handled)" = resident ]; then
      ba=$(builder_of "$pa") bb=$(builder_of "$pb")
      [ "$ba" != "$bb" ] || fail "round $round: the builds of two workspaces ran in one process $ba"
      if proc_alive "$ba" && proc_alive "$bb"; then fail "round $round: both processes $ba and $bb survive"; fi
    fi
    pair_survivor_ok "$pa" "$LAKE_RESIDENT_DIR"
    pair_survivor_ok "$pb" "$PRIV_B"
    registry_in_pod_only "$PRIV_B"
  done
}

case_reservationBusy() {
  echo "== reservationBusy"
  local cx cxout id sx px
  mkpkg rb-x Rbx
  mkpkg rb-y Rby
  mkpkg rb-z Rbz
  stop_residents
  wait_no_procs
  if ! resident_on; then
    inb rb-x LAKE_RESIDENT_START_DELAY_MS=25000 LAKE_RESIDENT_START_TIMEOUT=90 --
    want_exit 0
    expect_resident "$RB_PID"
    inb rb-y LAKE_RESIDENT_START_TIMEOUT=1 --
    want_exit 0
    expect_resident "$RB_PID"
    inb rb-z "LAKE_RESIDENT_DIR=$PRIV_B" --
    want_exit 0
    expect_resident "$RB_PID"
    return 0
  fi
  # rb-x's client reserves the slot and starts a process that waits 25 s before its first record; the reservation's
  # stored deadline comes from that client's own start timeout, 90 s
  cd "$WORK/rb-x"
  rbuild_bg LAKE_RESIDENT_START_DELAY_MS=25000 LAKE_RESIDENT_START_TIMEOUT=90 --
  cx=$RB_PID cxout=$RB_OUT
  cd "$WORK"
  id=
  for _ in $(seq 100); do
    if id=$(pod_reserved_id); then break; fi
    sleep 0.1
  done
  [ -n "$id" ] || fail "no reserved pod entry within 10 s: $(cat "$LAKE_RESIDENT_POD_DIR"/pod/*.json 2>/dev/null)"
  for _ in $(seq 100); do
    if sx=$(resident_serve_pid "$id"); then break; fi
    sleep 0.1
  done
  [ -n "$sx" ] || fail "no process runs for the reservation $id"
  # The reservation occupies the slot, though its process has no record, endpoint or lifetime lock yet
  [ ! -e "$LAKE_RESIDENT_DIR/$id.json" ] || fail "the delayed process wrote its record before its delay ended"
  sleep 2
  # Another workspace with the same private directory, whose own start timeout (1 s) the reservation's age passed: the
  # reservation's stored deadline counts, so it builds in its own process
  inb rb-y LAKE_RESIDENT_START_TIMEOUT=1 --
  want_exit 0
  expect_local "$RB_PID" pod-busy
  [ "$(builder_of "$RB_PID")" = "$RB_PID" ] || fail "client $RB_PID: want its own pid as builderPid"
  # Another workspace with another private directory
  inb rb-z "LAKE_RESIDENT_DIR=$PRIV_B" --
  want_exit 0
  expect_local "$RB_PID" pod-busy
  # The reservation stays reserved, rb-x's client still waits for its process, and no other process started
  expect_phase "$LAKE_RESIDENT_POD_DIR" "$id" reserved
  kill -0 "$cx" 2>/dev/null || fail "rb-x's client ended before its process was ready"
  procs_are "$sx"
  # Once its process is ready, rb-x's build runs in it
  await_client "$cx" 120
  RB_PID=$cx RB_OUT=$cxout
  want_exit 0
  expect_resident "$cx"
  expect_new "$cx" true
  px=$(builder_of "$cx")
  test_exp "$px" = "$sx"
  test_exp "$(id_in "$px" "$LAKE_RESIDENT_DIR")" = "$id"
  expect_phase "$LAKE_RESIDENT_POD_DIR" "$id" admitted
  pod_entry_ok "$LAKE_RESIDENT_POD_DIR" "$id" "$LAKE_RESIDENT_DIR"
  procs_are "$px"
}

case_idleStopRace() {
  echo "== idleStopRace"
  local pa ida rec ca caout cb retiring
  mkpkg ir-a Ira
  mkpkg ir-b Irb
  stop_residents
  inb ir-a --
  want_exit 0
  expect_resident "$RB_PID"
  if ! resident_on; then
    inb ir-b --
    want_exit 0
    expect_resident "$RB_PID"
    return 0
  fi
  # The process: a SIGTERM while it runs an accepted build ends no build; the process ends after that build. A second
  # SIGTERM, as a second client's stop of the same victim sends where it reads the victim's record as idle, ends no build
  # either
  pa=$(builder_of "$RB_PID")
  hold_module ir-a Ira "$WORK/ir1.started" "$WORK/ir1.go"
  cd "$WORK/ir-a"
  rbuild_bg --
  ca=$RB_PID caout=$RB_OUT
  cd "$WORK"
  wait_file "$WORK/ir1.started" 60 || fail "ir-a's build did not reach its held module within 60 s"
  resident_signal TERM "$pa" "$(proc_start_time "$pa")"
  sleep 1
  resident_signal TERM "$pa" "$(proc_start_time "$pa")"
  sleep 2
  proc_alive "$pa" || fail "the process $pa ended on a second SIGTERM during its accepted build"
  kill -0 "$ca" 2>/dev/null || fail "ir-a's build ended on its process's SIGTERM"
  touch "$WORK/ir1.go"
  await_client "$ca" 60
  RB_PID=$ca RB_OUT=$caout
  want_exit 0
  expect_resident "$ca"
  [ "$(builder_of "$ca")" = "$pa" ] || fail "ir-a's build did not run in its process $pa"
  wait_gone "$pa" 10 || fail "the process $pa did not end after the build that its SIGTERM waited for"

  # The client: ir-b's client reads the victim's activity as idle (the test writes `idle` in its record while it builds,
  # as where that read came just before the victim accepted ir-a's client), marks it `retiring` and stops it; the
  # victim proves busy, so the client keeps its slot occupied, restores its phase and builds in its own process
  mkpkg ir-a Ira
  inb ir-a --
  want_exit 0
  expect_resident "$RB_PID"
  expect_new "$RB_PID" true
  pa=$(builder_of "$RB_PID")
  ida=$(id_in "$pa" "$LAKE_RESIDENT_DIR")
  rec=$LAKE_RESIDENT_DIR/$ida.json
  hold_module ir-a Ira "$WORK/ir2.started" "$WORK/ir2.go"
  cd "$WORK/ir-a"
  rbuild_bg --
  ca=$RB_PID caout=$RB_OUT
  cd "$WORK"
  wait_file "$WORK/ir2.started" 60 || fail "ir-a's build did not reach its held module within 60 s"
  wait_rec_state "$rec" building 10 ||
    fail "the record $rec did not reach state building within 10 s: $(cat "$rec" 2>/dev/null)"
  rec_set_state "$rec" building idle
  cd "$WORK/ir-b"
  rbuild_bg --
  cb=$RB_PID
  cd "$WORK"
  retiring=0
  for _ in $(seq 150); do
    if [ "$(pod_phase "$LAKE_RESIDENT_POD_DIR/pod/$ida.json")" = retiring ]; then retiring=1; break; fi
    kill -0 "$cb" 2>/dev/null || break
    sleep 0.1
  done
  # The victim's true state, before the client reads it again after its stop timeout
  rec_set_state "$rec" idle building
  [ "$retiring" = 1 ] || fail "ir-b's client did not mark the victim retiring"
  await_client "$cb" 60
  want_exit 0
  expect_local "$cb" pod-busy
  proc_alive "$pa" || fail "the victim $pa ended while its accepted build ran"
  kill -0 "$ca" 2>/dev/null || fail "ir-a's build ended before the test let its module go"
  expect_phase "$LAKE_RESIDENT_POD_DIR" "$ida" admitted
  procs_are "$pa"
  touch "$WORK/ir2.go"
  await_client "$ca" 60
  RB_PID=$ca RB_OUT=$caout
  want_exit 0
  expect_resident "$ca"
  [ "$(builder_of "$ca")" = "$pa" ] || fail "ir-a's build did not run in its process $pa"
  wait_gone "$pa" 10 || fail "the process $pa did not end after the build that its SIGTERM waited for"
  # The slot frees once the process is gone: ir-b's next client starts its own
  inb ir-b --
  want_exit 0
  expect_resident "$RB_PID"
  expect_new "$RB_PID" true
  procs_are "$(builder_of "$RB_PID")"
}

case_privateDirGone() {
  echo "== privateDirGone"
  local pg pg2 pa ida pb pa2 ida2 st2 cc
  mkpkg pg-a Pga
  mkpkg pg-b Pgb
  mkpkg pg-c Pgc
  resident_new_dir pg
  resident_new_dir pg2
  stop_residents
  inb pg-a "LAKE_RESIDENT_DIR=$pg" --
  want_exit 0
  expect_resident "$RB_PID"
  if ! resident_on; then
    inb pg-b --
    want_exit 0
    expect_resident "$RB_PID"
    return 0
  fi
  pa=$(builder_of "$RB_PID")
  ida=$(id_in "$pa" "$pg")
  pod_entry_ok "$LAKE_RESIDENT_POD_DIR" "$ida" "$pg"
  # The process: its private directory disappears; it exits and leaves its pod entry. The process can still write in it
  # (the record with its Lake build's digests, after the first build's hash), so a removal can meet a new file
  local tries=0
  until rm -rf "$pg" 2>/dev/null && [ ! -e "$pg" ]; do
    tries=$((tries + 1))
    [ "$tries" -lt 50 ] || fail "the private directory $pg is still there after 50 removals"
    sleep 0.1
  done
  wait_gone "$pa" 5 || fail "the process $pa still runs 5 s after its private directory disappeared"
  [ -f "$LAKE_RESIDENT_POD_DIR/pod/$ida.json" ] || fail "the process $pa removed its pod entry"
  # The next client proves its exit by the registered identities, removes its entry and its secret, and starts its own
  inb pg-b --
  want_exit 0
  expect_resident "$RB_PID"
  expect_new "$RB_PID" true
  pb=$(builder_of "$RB_PID")
  procs_are "$pb"
  [ ! -e "$LAKE_RESIDENT_POD_DIR/pod/$ida.json" ] || fail "the pod entry of the exited process $pa remains"
  [ ! -e "$(resident_secret "$ida")" ] || fail "the secret of the exited process $pa remains"

  # A live process whose private files are gone keeps its slot. Stopped, it cannot notice the loss; a client of another
  # workspace either builds in its own process, or stops it with a checked kill and starts its own only after its exit.
  stop_residents
  inb pg-a "LAKE_RESIDENT_DIR=$pg2" --
  want_exit 0
  expect_resident "$RB_PID"
  pa2=$(builder_of "$RB_PID")
  ida2=$(id_in "$pa2" "$pg2")
  st2=$(proc_start_time "$pa2")
  resident_signal STOP "$pa2" "$st2"
  rm -rf "$pg2"
  resident_watch_start
  cd "$WORK/pg-c"
  rbuild_bg --
  cc=$RB_PID
  cd "$WORK"
  await_client "$cc" 60
  resident_watch_stop
  want_exit 0
  case "$(rfield "$cc" handled)" in
    local)
      expect_local "$cc" pod-busy
      proc_alive "$pa2" "$st2" || fail "the process $pa2 ended, but client $cc built as today"
      [ -f "$LAKE_RESIDENT_POD_DIR/pod/$ida2.json" ] || fail "client $cc removed the pod entry of the live process $pa2"
      ;;
    resident)
      expect_new "$cc" true
      if proc_alive "$pa2" "$st2"; then fail "client $cc started a process while $pa2 runs"; fi
      [ "$(builder_of "$cc")" != "$pa2" ] || fail "client $cc's build ran in the stopped process $pa2"
      [ ! -e "$LAKE_RESIDENT_POD_DIR/pod/$ida2.json" ] || fail "the pod entry of the stopped process $pa2 remains"
      ;;
    *) fail "client $cc: want handled resident, or local with reason pod-busy; line: $(rline "$cc")" ;;
  esac
  # The stopped process goes on, finds its files gone and exits
  resident_signal CONT "$pa2" "$st2"
  wait_gone "$pa2" 5 || fail "the process $pa2 still runs 5 s after it went on without its private directory"
}

case_lockInode() {
  echo "== lockInode"
  local lock ino holder
  mkpkg li-a Lia
  mkpkg li-b Lib
  stop_residents
  inb li-a --
  want_exit 0
  expect_resident "$RB_PID"
  if ! resident_on; then
    inb li-b --
    want_exit 0
    expect_resident "$RB_PID"
    return 0
  fi
  lock=$LAKE_RESIDENT_POD_DIR/pod.lock
  [ -f "$lock" ] || fail "no pod.lock in $LAKE_RESIDENT_POD_DIR"
  ino=$(stat -c '%d:%i' "$lock")
  # A process that holds the lock file open (on its descriptor 3) keeps its inode in use, so that a file that replaced
  # it would show another
  (
    exec 3< "$lock"
    exec sleep 300
  ) &
  holder=$!
  # Admissions: two workspaces stop each other's idle process in turn, a build of a kept process, the test's stop, and
  # another admission
  wait_idle "$(builder_of "$RB_PID")"
  inb li-b --
  want_exit 0
  expect_resident "$RB_PID"
  expect_new "$RB_PID" true
  wait_idle "$(builder_of "$RB_PID")"
  inb li-a --
  want_exit 0
  expect_resident "$RB_PID"
  expect_new "$RB_PID" true
  inb li-a --
  want_exit 0
  expect_resident "$RB_PID"
  expect_new "$RB_PID" false
  stop_residents
  inb li-b --
  want_exit 0
  expect_resident "$RB_PID"
  expect_new "$RB_PID" true
  # The path still names the first file, which was never unlinked
  test_exp "$(stat -c '%d:%i' "$lock")" = "$ino"
  test_exp "$(stat -L -c '%d:%i' "/proc/$holder/fd/3")" = "$ino"
  test_exp "$(stat -L -c %h "/proc/$holder/fd/3")" = 1
  kill "$holder"
  wait "$holder" || true
}

case_podDirIsolation() {
  echo "== podDirIsolation"
  local pod2 pa pb pc pd ida idb
  resident_new_pod_dir pod2
  mkpkg is-a Isa
  mkpkg is-b Isb
  mkpkg is-c Isc
  mkpkg is-d Isd
  stop_residents
  inb is-a --
  want_exit 0
  expect_resident "$RB_PID"
  pa=$(builder_of "$RB_PID")
  inb is-b "LAKE_RESIDENT_POD_DIR=$pod2" --
  want_exit 0
  expect_resident "$RB_PID"
  pb=$(builder_of "$RB_PID")
  resident_on || return 0
  [ "$pb" != "$pa" ] || fail "is-b's build ran in is-a's process $pa"
  # At limit 1, each pod directory keeps its own idle process, and its own entry
  procs_in "$LAKE_RESIDENT_POD_DIR" "$pa"
  procs_in "$pod2" "$pb"
  ida=$(id_in "$pa" "$LAKE_RESIDENT_DIR")
  idb=$(id_in "$pb" "$LAKE_RESIDENT_DIR")
  pod_entry_ok "$LAKE_RESIDENT_POD_DIR" "$ida" "$LAKE_RESIDENT_DIR"
  pod_entry_ok "$pod2" "$idb" "$LAKE_RESIDENT_DIR"
  [ ! -e "$pod2/pod/$ida.json" ] || fail "is-a's entry is in $pod2 too"
  [ ! -e "$LAKE_RESIDENT_POD_DIR/pod/$idb.json" ] || fail "is-b's entry is in $LAKE_RESIDENT_POD_DIR too"
  wait_idle "$pb"
  # Work in one pod directory stops only its own process
  inb is-c "LAKE_RESIDENT_POD_DIR=$pod2" --
  want_exit 0
  expect_resident "$RB_PID"
  expect_new "$RB_PID" true
  pc=$(builder_of "$RB_PID")
  procs_in "$pod2" "$pc"
  procs_in "$LAKE_RESIDENT_POD_DIR" "$pa"
  wait_idle "$pa"
  inb is-d --
  want_exit 0
  expect_resident "$RB_PID"
  expect_new "$RB_PID" true
  pd=$(builder_of "$RB_PID")
  procs_in "$LAKE_RESIDENT_POD_DIR" "$pd"
  procs_in "$pod2" "$pc"
}

case_privateDirs() {
  echo "== privateDirs"
  local open openpod real podreal link podlink d
  mkpkg pd-a Pda
  resident_new_dir open
  resident_new_pod_dir openpod
  resident_new_dir real
  resident_new_pod_dir podreal
  chmod 0777 "$open" "$openpod"
  link=$RBUILDS/private-link
  podlink=$RBUILDS/pod-link
  ln -s "$real" "$link"
  ln -s "$podreal" "$podlink"
  for d in "LAKE_RESIDENT_DIR=$open" "LAKE_RESIDENT_POD_DIR=$openpod" "LAKE_RESIDENT_DIR=$link" \
      "LAKE_RESIDENT_POD_DIR=$podlink"; do
    inb pd-a "$d" --
    want_exit 0
    expect_local "$RB_PID" dir-not-covered
  done
  for d in "$open" "$openpod" "$real" "$podreal"; do
    [ -z "$(ls -A "$d")" ] || fail "privateDirs: a client wrote in $d: $(ls -A "$d" | tr '\n' ' ')"
  done
}

case_privateDirSwap() {
  echo "== privateDirSwap"
  local shim target dir id
  mkpkg sw-a Swa
  stop_residents
  shim=$WORK/realpath-swap.so
  cc -shared -fPIC -o "$shim" "$RESIDENT_TEST_DIR/RealpathSwap.c" -ldl ||
    fail "privateDirSwap: cc could not build the preload RealpathSwap.c"
  # The private directory: with `LAKE_RESIDENT_LOG` empty, the client log is `clients.log` of the directory that the
  # client accepted, with the process off too
  resident_new_dir target
  dir=$(mktemp -u /tmp/lake-resident-swap.XXXXXX)
  resident_track_dir "$dir"
  ln -s "$target" "$dir"
  inb sw-a "LD_PRELOAD=$shim" "REALPATH_SWAP=$dir" "LAKE_RESIDENT_DIR=$dir" LAKE_RESIDENT_LOG= --
  want_exit 0
  [ -d "$dir" ] && [ ! -L "$dir" ] || fail "privateDirSwap: the preload did not put a directory in place of the link $dir"
  [ -z "$(ls -A "$target")" ] ||
    fail "privateDirSwap: a client whose private directory $dir was a link wrote in its target: $(ls -A "$target" | tr '\n' ' ')"
  RLOG=$dir/clients.log expect_resident "$RB_PID"
  resident_on || return 0
  id=$(id_in "$(RLOG=$dir/clients.log builder_of "$RB_PID")" "$dir")
  pod_entry_ok "$LAKE_RESIDENT_POD_DIR" "$id" "$dir"
  # The pod directory
  resident_new_pod_dir target
  dir=$(mktemp -u /tmp/lake-resident-swap.XXXXXX)
  resident_track_pod_dir "$dir"
  ln -s "$target" "$dir"
  inb sw-a "LD_PRELOAD=$shim" "REALPATH_SWAP=$dir" "LAKE_RESIDENT_POD_DIR=$dir" --
  want_exit 0
  [ -d "$dir" ] && [ ! -L "$dir" ] || fail "privateDirSwap: the preload did not put a directory in place of the link $dir"
  [ -z "$(ls -A "$target")" ] ||
    fail "privateDirSwap: a client whose pod directory $dir was a link wrote in its target: $(ls -A "$target" | tr '\n' ' ')"
  expect_resident "$RB_PID"
  id=$(id_in "$(builder_of "$RB_PID")" "$LAKE_RESIDENT_DIR")
  pod_entry_ok "$dir" "$id" "$LAKE_RESIDENT_DIR"
  stop_residents
}

case_statusPodDir() {
  echo "== statusPodDir"
  local pid id plant listener lstart port open linked link pod out rc
  mkpkg st-a Sta
  stop_residents
  inb st-a --
  want_exit 0
  expect_resident "$RB_PID"
  resident_on || return 0
  pid=$(builder_of "$RB_PID")
  id=$(id_in "$pid" "$LAKE_RESIDENT_DIR")
  wait_idle "$pid"
  # The listener holds the planted record's lock and counts the connections to its port
  resident_new_dir plant
  "${PYTHON:-python3}" -c 'import fcntl, os, socket, sys
lock = open(sys.argv[1], "a")
fcntl.flock(lock, fcntl.LOCK_EX)
s = socket.socket()
s.bind(("127.0.0.1", 0))
s.listen(8)
with open(sys.argv[2] + ".tmp", "w") as f:
    f.write(str(s.getsockname()[1]))
os.rename(sys.argv[2] + ".tmp", sys.argv[2])
while True:
    c, _ = s.accept()
    with open(sys.argv[3], "a") as f:
        f.write("connection\n")
    c.close()' "$plant/$id.lock" "$WORK/status-listener.port" "$WORK/status-listener.connections" \
    > "$WORK/status-listener.log" 2>&1 &
  listener=$!
  lstart=$(proc_start_time "$listener")
  poll 10 test -s "$WORK/status-listener.port" ||
    { cat "$WORK/status-listener.log"; fail "statusPodDir: the listener did not start"; }
  port=$(cat "$WORK/status-listener.port")
  # The planted record and entries: the live process's, with the listener's identity and port
  jq -c --argjson pid "$listener" --argjson start "$lstart" --argjson port "$port" \
    '.pid = $pid | .startTime = $start | .port = $port' "$LAKE_RESIDENT_DIR/$id.json" > "$plant/$id.json"
  resident_new_pod_dir open
  chmod 0777 "$open"
  resident_new_pod_dir linked
  link=$RBUILDS/status-pod-link
  ln -s "$linked" "$link"
  for pod in "$open" "$linked"; do
    mkdir "$pod/pod"
    jq -c --arg dir "$plant" --arg rec "$plant/$id.json" --argjson pid "$listener" --argjson start "$lstart" \
      '.phase = "admitted" | .dir = $dir | .record = $rec | .server = {pid: $pid, startTime: $start}' \
      "$LAKE_RESIDENT_POD_DIR/pod/$id.json" > "$pod/pod/$id.json"
  done
  for pod in "$open" "$link"; do
    rc=0
    out=$(cd "$WORK/st-a" && LAKE_RESIDENT_POD_DIR=$pod timeout 30 "$LAKE" resident status 2>&1) || rc=$?
    echo "lake resident status with the pod directory $pod: exit $rc, output '$out'"
    [ ! -s "$WORK/status-listener.connections" ] ||
      fail "statusPodDir: lake resident status with the pod directory $pod connected to the port of the entry planted there"
    test_exp "$rc" = 1
    test_exp -z "$out"
  done
  kill "$listener"
  wait "$listener" 2>/dev/null || true
  stop_residents
}

case_privateDirs
case_privateDirSwap
case_statusPodDir
case_idleLongest
case_podMax2
case_podDirDefault
case_busy
case_otherBuildStops
case_simultaneous
case_differentDirectoriesIdle
case_differentDirectoriesBusy
case_differentDirectories
case_reservationBusy
case_idleStopRace
case_privateDirGone
case_lockInode
case_podDirIsolation

resident_end
