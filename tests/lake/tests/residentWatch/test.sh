#!/usr/bin/env bash
# The watch and the kept results of the resident process: each case builds a copy of a fixture package of this directory
# in the case's resident process, against a fresh Lake's build (LAKE_RESIDENT=0) of a copy of the same tree made just
# before the build where the case says so, and reads the client's log line (`watch`, `reusedModules`, `checkedModules`,
# `targetModules`, `refetchedKeys`, `keepStopped`) and the watch log (LAKE_RESIDENT_WATCH_LOG).
#
# RESIDENT_WATCH_CASES='<case> ...' runs only the named cases (default: every case). Each case runs alone, in a run of
# this script of its own (RESIDENT_WATCH_CASE=<case>), and the test fails after the last one where any failed.
# `stampsWritten` and `keepStopped` run each of their subcases the same way, in a run of its own
# (RESIDENT_WATCH_STEP=<step>, which set from outside runs only that step), and fail after the last step where any
# failed.
#
# What a case asserts about the build's results (its exit, its job lines less their times and its outputs, against the
# fresh Lake's) fails the case at once. What it asserts about the watch (the line's watch fields, the watch log, the
# status reply's `watch` and `named`, `lake resident status --place`) is recorded (`WATCH-FAIL:` lines) and fails the
# case at its end, so that a run shows each of a case's watch assertions and that the rest of the case ran. At the first
# such failure on a build, the case prints that build's state and that of the previous build of its process
# (`show_failed_build`), and for a build that started a new process after an earlier resident build of the case, what
# shows why that build's process ended (`show_ended`). The run prints once, at its start, the runner's inotify limits
# and the inotify instances that the user holds (`inotify:`).
#
# With LAKE_RESIDENT=0 (the run with the process off) every build runs with the process off: each line gives
# `reason: off`, and a case asserts no resident status and no process record, then passes with no `SKIP:` line.
# Assertions about the disabled watch run only with the process on; those about the link record and carry log,
# which Lake writes with the process off too, are recorded in both runs. Off Linux, or when a first build gives
# `watch: unavailable`, the case prints `SKIP:` and passes. `overflowKernel` and `overflowNewDir` also skip when
# /proc/sys/fs/inotify/max_queued_events does not exist (gVisor), unless the process is off. `aliasedRoots` leaves out
# its check of the kernel's watch count, with a `SKIP:` line, where the fdinfo of its process's inotify descriptor gives
# no `inotify wd:` lines (gVisor).
#
# The test settings that hold the walk, the check or the keep, which a case exports for each of its builds, so
# that its builds run in one process also where the key holds them: LAKE_RESIDENT_WATCH_HOLD_WALK=<file>[:<directory>]
# holds the walk while <file> does not exist, before its first `inotify_add_watch`, or once it has watched and listed
# <directory> (relative to the workspace's root), so that a directory made in the hold reaches the walk by its event
# alone; LAKE_RESIDENT_WATCH_HOLD_CHECK=<file> holds the background check before its end, and `nostop:<file>` keeps it
# held after a stop; LAKE_RESIDENT_WATCH_HOLD_NOTIFY=<file> holds the background task after the walk's publish, before
# it writes the record under the process's status; LAKE_RESIDENT_WATCH_HOLD_RETIRED=<file> holds the walk after its
# first read of the events of the watches that it removed (a setup's old watches); and
# LAKE_RESIDENT_WATCH_HOLD_KEEP=<point>:<file> holds the keep at `modules`, `fill`, `links` or `publish`. A stop ends
# each of these holds but `nostop:`. Each file lies in the case's directory, which no watch covers.
#
# The shapes these cases read, which the watch writes:
# - The watch log, one JSON object to a line. At each build's start, `{"kind": "classes", "units": [{"key", "classes":
#   [...]}]}` (each unit that is not clean, with every class that holds: `named`, `target`, `linked`, `service`,
#   `above`, `dropped`). After the build's keep, before the process's record reads idle, `{"kind": "build", "watch",
#   "named": [{"path", "by": "watch"|"stat"}] (at most 1,000), "namedCount", "tableMismatch", "modules": [{"module",
#   "outcome": "reused"|"checked"|"built", "keysRun", "reason"}], "units": [{"key", "reason"}], "buildCache": [{"key",
#   "branch": "taken"|"not taken"}], "keep": {"candidates", "records", "counted", "notCounted", "linked"}, "carryNs"}`:
#   a module that is not `reused` gives its first reason (`named`, `target`, `linked`, `service`, `above`), and `units`
#   gives each other unit that is not clean (a module's link key, a library's, a package's or an executable's key, by
#   `Lake.BuildKey.toString`) with its reason. The object also gives `invocation` (the build's invocation id), `startAt`
#   and `exitAt` (when the build started to run, after any wait for a stop and a drop, and when it sent its `exit`
#   frame, in ms on the clock of the client line's `at`), `storeAtStart` (the entries of its store at its start),
#   `storeHook` (whether the build ran with a store hook), `stopWaitMs` (its wait for the stop of a keep, walk or check,
#   from its stop request or from the start of that work where it came later) and `dropMs` (its wait for the drops of
#   the stores that a stopped keep or check held). A build whose keep a later build stopped gives instead, at the
#   stop, `{"kind": "build", "stopped": true, "stopPoint", "startAt", "exitAt"}` with its `exit` frame's fields and no
#   module list. For each candidate of the keep's read of the link records, `{"kind": "candidate", "path", "key",
#   "names": [{"path", "f", "own": {"f", "d", "i", "c"}, "latest": {"f", "k"}, "counted", "failed"}]}`.
# - Background lines in the watch log, with `at` on that clock, in the log of the last build before them: the walk's
#   `{"kind": "setup", "step"}` with the step `walkStart`, `walkParked` (with `droppedEvents`, the events that this walk
#   dropped before it parked), `walkResumed`, `retiredHeld` (the hold of LAKE_RESIDENT_WATCH_HOLD_RETIRED, with
#   `droppedEvents` after the first read), `added` (a directory that it watched on an event that it read before its
#   publish, with its `path`) or `published` (with `walkLstats`, its `lstat` calls, `watches`: [{"path", "source"}],
#   each watched directory sorted by path, `watchCount`, `links`, the symbolic links that it recorded, sorted, and
#   `droppedEvents`, the events that it read that no published table holds); the background check's `{"kind": "check",
#   "step", "invocation"}` with the step `start`, `stopped` or `end` and the invocation of the build whose keep it reads
#   (`end` also gives the counts `kept` and `dropped`, and `droppedUnits`, the keys of the units that it dropped); and a
#   stopped keep's `{"kind": "keepStopped", "point", "requestAt"}` (`requestAt`: when a build asked the stop; `at`: when
#   the keep reached it).
# - `lake resident status`: its first line `jobResults=<n> storeEntries=<n>`; where the process's watch is not off, a
#   line `watch=<value> named=<count>`, then one line `named <path>` for each of at most 100 named paths; last, a line `memoryReads=<n> memoryReadAtMs=<n> memoryReadMs=<n>`.
# - `lake resident status --place <file>`: for each path of the file, one line `<path>\t<kind>\t<value>[\t<reason>]`:
#   `module\t<module>`, `key\t<key> ...` (the keys it names), `none\t<class>\t<reason>` (a class of paths that names
#   nothing), or `unplaced\t<why>`.
# - The link record of a tree, `<LAKE_CACHE_DIR>/links/<key>.jsonl` and `<key>.dirs.jsonl` with `<key>.lock`,
#   `<key>` the first 32 hexadecimal digits of the SHA-256 of the real path of the workspace's root.
# - LAKE_LINK_CARRY_LOG: one line for each build, with the process off and on, `{"check": <bool>, "trigger": <name or
#   null>, "carryNs": <n>, "names": <n>}`: whether the carry check ran in the build, and the trigger that ran it.
ALL_CASES=(available noChange plainHit console restart otherProcess renameOver editLeaf editImported editThenBuild
  outputRemoved cacheEntryRemoved newModule deletedModule otherPaths exeRootOutput hiddenGlobModule anonymousGlob
  hiddenBaseGlob srcUnderBuild sideNameModule overflowCap overflowKernel overflowNewDir gap rootGone rootRemade
  buildDirLater cacheDirLater reload ancestorRetarget firstOffPath buildDuringWalk walkLockFree retiredDrain gapWindow
  gapWindowQ walkEvents checkHeld idleDuringCheck exitAtNotify checkFailedFetch keepStopped checkNewest keepWaitOn linkedQueued
  editDuringBuild newDuringKeep drainDuringStart
  ownWrites ownWritesCache ownWritesCacheNoRestore checkKeepsCompiled stampsWritten hashKeptNoLink outputsFile rehash
  verbosityChange
  ignoredHoldVars
  wfailReplay partialWfail statusKept off statusPlace placeFixtures recordParse serviceLog serviceLink serviceDownUp
  nativeOutputRemoved outputDirOutside partialLink linkAfterElab ccChange bootstrapHeader nonModuleDep partialNeeds
  generatorImporter newImportNeeds importerLink generatorImporterPrecompiled dropImportNeeds inputAfterGenerator
  needsReadsHeader staleCarry createOnce countProbeNeeds sharedReach buildCacheDep replayEqual targetWritesSource
  targetWritesAfterReach targetPartialReach drainRecreated drainRecreatedFallback drainKeepsAbove walkRemovedUnit
  walkFailedUnit
  emptyStartStore
  walkFirstRun
  walkDroppedFill walkCacheProbe
  symlinkSource symlinkDir symlinkRetarget symlinkNewModule symlinkOutsideGlob noDtypeWalk listingTypes aliasedRoots
  hardLinkSource hardLinkLater hardLinkOutput hardLinkTrace
  hardLinkExeTrace hardLinkOutputNoCache hardLinkLib linkRecordShared cpAlCopy linkRecordStale linkRecordRevived
  outputLinkNotEntry
  linkRecordTorn linkRecordOlder linkRecordRewrite linkRecordWaiter linkRecordSource linkCarryRebuild linkCarryCacheOff
  linkCarryNativeOnly linkCarryBroken linkCarryUnstamped linkCarryEarlyWrite linkCarryInterleave linkCarryCompact
  linkCarryIdle ignoredResultVar ignoredReportVar serviceDownUpNative outputRemovedDuringBuild sameOutputFields)
# inotify_line: one `inotify:` line, the runner's inotify limits (`absent` where a file does not exist) and the inotify
# instances that the user's processes hold (descriptors whose link is `anon_inode:inotify`, or gVisor's
# `anon_inode:[inotifyfd:<n>]`)
inotify_line() {
  local f v line=inotify: p fd n=0
  for f in max_user_instances max_user_watches max_queued_events; do
    v=$(cat "/proc/sys/fs/inotify/$f" 2>/dev/null) || v=absent
    line+=" $f=$v"
  done
  # One `readlink` for each descriptor: given them all at once, uutils' readlink can print none
  for p in /proc/[0-9]*; do
    [ -O "$p" ] || continue
    for fd in "$p"/fd/*; do
      case $(readlink "$fd" 2>/dev/null) in anon_inode:inotify | 'anon_inode:[inotifyfd:'*) n=$((n + 1)) ;; esac
    done
  done
  echo "$line user_instances=$n"
}
if [ -z "${RESIDENT_WATCH_CASE:-}" ]; then
  ./clean.sh
  inotify_line
  failed=()
  for c in ${RESIDENT_WATCH_CASES:-${ALL_CASES[*]}}; do
    rc=0
    RESIDENT_WATCH_CASE=$c ./test.sh || rc=$?
    echo "residentWatch case $c: exit $rc"
    if [ "$rc" != 0 ]; then failed+=("$c"); fi
  done
  if [ ${#failed[@]} -gt 0 ]; then echo "FAIL: residentWatch cases ${failed[*]}"; exit 1; fi
  exit 0
fi
CASE=$RESIDENT_WATCH_CASE
source ../common.sh
source ../resident-lib.sh

# The watch is Linux's inotify; elsewhere it is `unavailable` (and the process is read through Linux's /proc)
if [ "$UNAME" != Linux ]; then
  echo "SKIP: residentWatch $CASE: the watch is unavailable off Linux"
  exit 0
fi

resident_setup
PYTHON=${PYTHON:-python3}
WORK=$RESIDENT_TEST_DIR/work
export LAKE_RESIDENT_POD_MAX=2 LAKE_RESIDENT_IDLE=600
export LAKE_ARTIFACT_CACHE=false LAKE_RESTORE_ARTIFACTS=false
unset LAKE_REMOTE_EXEC LAKE_REMOTE_CACHE LAKE_REMOTE_CACHE_QUEUE LAKE_KEPT_CHECKER LAKE_KEPT_EXCLUDE \
  LAKE_RESIDENT_ENV_IGNORE LAKE_RESIDENT_WATCH LAKE_RESIDENT_WATCH_MAX_NAMED LAKE_RESIDENT_WATCH_DRAIN_HOLD \
  LAKE_RESIDENT_WATCH_NO_DTYPE LAKE_RESIDENT_WATCH_HOLD_WALK LAKE_RESIDENT_WATCH_HOLD_CHECK \
  LAKE_RESIDENT_WATCH_HOLD_NOTIFY LAKE_RESIDENT_WATCH_HOLD_RETIRED LAKE_RESIDENT_WATCH_HOLD_KEEP LAKE_LINK_CARRY_LOG \
  LAKE_RESIDENT_HOLD_LOAD LAKE_RESIDENT_HOLD_EXIT
SERVICE=0
FRESH_N=0
WB_FIRST=1
BUILDER=
WFAILS=()
WOBJ='{}'
# The watch log object of each build that `wobj` read, by client pid; the builds whose state a failure printed
declare -A WOBJS=() SHOWN=()
# What `keep_builder` kept of each resident build, by client pid: its process's record, the state of its workspace's
# configuration files, and the client of the case's resident build before it; LAST_BUILD is the last such client
declare -A RECS=() CONFIGS=() BEFORE=()
LAST_BUILD=
declare -A BGS=()
track_bg() {
  local started
  started=$(proc_start_time "$1") || return 0
  BGS[$1]=$started
}
watch_cleanup() {
  local rc=$? p
  set +e
  if [ "$rc" != 0 ]; then resident_capture; fi
  if [ "$rc" != 0 ] && resident_on; then show_failed_build; fi
  if [ -n "${STAMPS_HOLD:-}" ]; then touch "$STAMPS_HOLD.go"; fi
  if [ -n "${IDLE_OBSERVER_PID:-}" ]; then
    resident_signal TERM "$IDLE_OBSERVER_PID" "$IDLE_OBSERVER_START"
    wait "$IDLE_OBSERVER_PID" 2>/dev/null || true
  fi
  if [ -n "${IDLE_RELEASE_PID:-}" ]; then
    resident_signal TERM "$IDLE_RELEASE_PID" "$IDLE_RELEASE_START"
    wait "$IDLE_RELEASE_PID" 2>/dev/null || true
  fi
  for p in "${!BGS[@]}"; do resident_signal KILL "$p" "${BGS[$p]}"; done
  # A held walk, check, notify, keep, load or exit goes on, so that the process ends on the trap's SIGTERM
  if [ -n "${CASE_DIR:-}" ]; then
    touch "$CASE_DIR/go" "$CASE_DIR/release" "$CASE_DIR/walk.go" "$CASE_DIR/check.go" "$CASE_DIR/notify.go" \
      "$CASE_DIR/keep.go" "$CASE_DIR/load.go" "$CASE_DIR/exit.go"
  fi
  (exit "$rc")
  resident_cleanup
}
trap watch_cleanup EXIT

# --- Deferred assertions about the watch ---

# wfail MESSAGE: records a failed watch assertion; the case fails at its end (`watch_end`)
wfail() {
  resident_on || return 0
  WFAILS+=("$*")
  echo "WATCH-FAIL: $CASE: $*"
  show_failed_build
}
# wexp WHAT GOT WANT: records a failure where GOT is not WANT
wexp() {
  resident_on || return 0
  if [ "$2" != "$3" ]; then wfail "$1: want $3, got $2"; fi
}
# rfail MESSAGE / rexp WHAT GOT WANT: as wfail and wexp, for an assertion about the link record or carry log, which
# Lake writes with the process off too, so that it is recorded in both runs
rfail() {
  WFAILS+=("$*")
  echo "WATCH-FAIL: $CASE: $*"
  if resident_on; then show_failed_build; fi
}
rexp() {
  if [ "$2" != "$3" ]; then rfail "$1: want $3, got $2"; fi
}
watch_end() {
  if [ ${#WFAILS[@]} -gt 0 ]; then
    fail "$CASE: ${#WFAILS[@]} watch assertions failed, the first: ${WFAILS[0]}"
  fi
  echo "residentWatch $CASE: passed"
}

# --- The case's tree ---

# copy_fixture DEST PACKAGE [OVERLAY]: DEST becomes a copy of the fixture package PACKAGE, with the files of the fixture
# directory OVERLAY over it (an overlay with a lakefile.lean replaces the package's lakefile.toml)
copy_fixture() {
  mkdir -p "$1"
  # The copies keep the fixtures' modes, and CI checks out tracked files read-only: make each copy writable before an
  # overlay or a case writes into it
  cp -a "$RESIDENT_TEST_DIR/$2/." "$1/"
  chmod -R u+w "$1"
  if [ -n "${3:-}" ]; then
    if [ -f "$RESIDENT_TEST_DIR/$3/lakefile.lean" ]; then rm -f "$1/lakefile.toml"; fi
    cp -a "$RESIDENT_TEST_DIR/$3/." "$1/"
    chmod -R u+w "$1"
  fi
}
# enter PACKAGE [OVERLAY]: the case's directory work/<case> (CASE_DIR; work/<case>-<CASE_SUB> where CASE_SUB is set, for
# a case's further package) and its tree CASE_DIR/tree (TREE), a copy of the fixture package PACKAGE with OVERLAY over
# it (`copy_fixture`); the case's watch log (CASE_DIR/watch.jsonl, which no watch covers) and Lake cache
# (CASE_DIR/cache); the current directory becomes the tree
enter() {
  CASE_DIR=$WORK/$CASE${CASE_SUB:+-$CASE_SUB}
  TREE=$CASE_DIR/tree
  copy_fixture "$TREE" "$1" "${2:-}"
  if [ -f "$TREE/lakefile.lean" ]; then cat "$RESIDENT_TEST_DIR/request-target.inc" >> "$TREE/lakefile.lean"; fi
  export LAKE_RESIDENT_WATCH_LOG=$CASE_DIR/watch.jsonl
  export LAKE_CACHE_DIR=$CASE_DIR/cache
  cd "$TREE"
  echo "# residentWatch: $CASE ($1${2:+ with $2})"
}

# settle: waits (at most 30 s) until the case's process reads idle, which it does only once its last build's keep
# ended; nothing where no process runs. The background walk and check run while it reads idle, so a case that needs the
# watch `on` calls `wait_watch_on`
settle() {
  local rec
  resident_on || return 0
  [ -n "$BUILDER" ] && proc_alive "$BUILDER" || return 0
  rec=$(resident_record "$BUILDER") || return 0
  wait_rec_state "$rec" idle 30 || echo "settle: the process $BUILDER does not read idle within 30 s"
}

# svc_env DIR: the environment of a build of the tree DIR in service mode, as residentReuse's, with the fake's store
# and log beside the tree (no watch covers them); one NAME=VALUE to a line
svc_env() {
  local dir=$1
  printf '%s\n' "LAKE_REMOTE_EXEC=grpc://fake:1" \
    "LAKE_REMOTE_EXEC_CLIENT=$RESIDENT_TEST_DIR/../remoteExec/fake_lean_remote.py" \
    "LAKE_REMOTE_EXEC_TOOLCHAIN=sha256:0000000000000000000000000000000000000000000000000000000000000001" \
    "LAKE_REMOTE_EXEC_SYSROOT=$SYSROOT" "LAKE_REMOTE_EXEC_FALLBACK=${SVC_FALLBACK:-fail}" \
    "LAKE_REMOTE_EXEC_LOG=$dir/${SVC_LOG:-remote.jsonl}" "FAKE_CAS=$dir/../cas" "FAKE_LOG=$dir/../fake.jsonl" \
    ${FAKE_DOWN_FILE:+"FAKE_DOWN_FILE=$FAKE_DOWN_FILE"}
}

# build_spec: convert requests for non-buildable internal facets into the lakefile's watchProbe target. Other
# arguments and environment settings pass through. This fetches the requested key; the CLI refuses to build it
# directly (`perhaps you meant lake query?`), while a lakefile target may fetch any facet.
build_spec() {
  BUILD_ENVS=() BUILD_ARGS=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do BUILD_ENVS+=("$1"); shift; done
  [ "${1:-}" != -- ] || shift
  local arg facet requests=''
  for arg in "$@"; do
    facet=${arg##*:}
    case "$arg" in
      *:*)
        case "$facet" in
          input|lean|header|imports|transImports|precompileImports|importInfo|presetup|setup|depTrace|depHash|deps|transDeps|defaultModules|modules|importArts|importAllArts|exportInfo|metaExportInfo|linkInfoExport|linkInfoNoExport)
            requests+="$arg "
            continue ;;
        esac ;;
    esac
    BUILD_ARGS+=("$arg")
  done
  if [ -n "$requests" ]; then
    printf '%s' "$requests" > ../request.txt
    BUILD_ARGS+=(watchProbe)
  fi
}

# wb [NAME=VALUE ...] -- ARGS: `lake build ARGS` in the current directory (with the service's environment where
# SERVICE=1); prints its output and asserts its line (`handled: resident`; with the process off `reason: off`) and its
# logged exit. WB_FROM is the watch log's size before it; BUILDER is its builder. Where the case's first build's line
# gives `watch: unavailable`, the case prints a `SKIP:` line and passes.
wb() {
  local -a envs=()
  if [ "$SERVICE" = 1 ]; then mapfile -t envs < <(svc_env "$PWD"); fi
  WB_FROM=$(fsize "$LAKE_RESIDENT_WATCH_LOG")
  WOBJ_FOR=
  build_spec "$@"
  build "${envs[@]}" "${BUILD_ENVS[@]}" -- "${BUILD_ARGS[@]}"
  cat "$RB_OUT"
  expect_resident "$RB_PID"
  [ "$(rfield "$RB_PID" exit)" = "$RB_EXIT" ] || fail "$CASE: client $RB_PID logged another exit than $RB_EXIT"
  if resident_on; then
    BUILDER=$(builder_of "$RB_PID")
    if [ "$WB_FIRST" = 1 ] && [ "$CASE" != available ] && [ "$(rfield "$RB_PID" watch)" = unavailable ]; then
      echo "SKIP: residentWatch $CASE: the watch is unavailable"
      exit 0
    fi
  fi
  WB_FIRST=0
  wtable
}
wb0() { wb "$@"; want_exit 0; }

# local_build [NAME=VALUE ...] -- ARGS: a fresh Lake's build here (LAKE_RESIDENT=0, `reason: off`), which must succeed
local_build() {
  local -a envs=()
  if [ "$SERVICE" = 1 ]; then mapfile -t envs < <(svc_env "$PWD"); fi
  build_spec "$@"
  build LAKE_RESIDENT=0 "${envs[@]}" "${BUILD_ENVS[@]}" -- "${BUILD_ARGS[@]}"
  cat "$RB_OUT"
  want_exit 0
  expect_local "$RB_PID" off
}

# warm [NAME=VALUE ...] -- ARGS: a fresh Lake builds the tree, then the case's process does: its first build
# (`watch: first`) checks every module as a fresh Lake checks it, and writes no output, so that its keep keeps every
# result; then the case waits until the watch is `on` (`wait_watch_on`), once the background walk and check have run
warm() {
  local_build "$@"
  wb0 "$@"
  lw first 0
  wait_watch_on
}

# against_fresh [--service] [--jobs-only] [--prepare CMD] [--first 'CMD ARG ...'] [NAME=VALUE ...] -- ARGS: copies the case's
# trees, its Lake cache and its `outside` directory (as they stand, with their hard links) to a new directory, builds
# the tree in the case's process (`wb`), then the copy of the tree with a fresh Lake (LAKE_RESIDENT=0, `reason: off`),
# and holds the two equal: the same exit, and (same.py) the same job lines less their times and the same outputs.
# --prepare runs CMD after copying, with FRESH_TREE set; --first runs CMD (its words split at spaces) on the case's
# build before the fresh build, so that the watch assertions it records stand where a comparison then ends the case.
# RB_* stay the case's build's; FRESH_TREE, FRESH_OUT and FRESH_EXIT are the fresh build's. The fresh build appends to a
# LAKE_LINK_CARRY_LOG of its own, so that a case's carry log holds only the lines of the case's builds.
against_fresh() {
  local -a flags=() copies=() envs=() first=()
  local fresh d pid code out from prepare='' here=$PWD
  while [ "${1:-}" = --service ] || [ "${1:-}" = --jobs-only ] || [ "${1:-}" = --first ] || [ "${1:-}" = --prepare ]; do
    case "$1" in
      --first) read -r -a first <<<"$2"; shift 2 ;;
      --prepare) prepare=$2; shift 2 ;;
      *) flags+=("$1"); shift ;;
    esac
  done
  settle
  FRESH_N=$((FRESH_N + 1))
  fresh=$CASE_DIR/fresh-$FRESH_N
  mkdir -p "$fresh"
  for d in tree second third cache outside cas; do
    if [ -e "$CASE_DIR/$d" ]; then copies+=("$CASE_DIR/$d"); fi
  done
  cp -a "${copies[@]}" "$fresh/"
  FRESH_TREE=$fresh/${TREE#"$CASE_DIR"/}
  if [ -n "$prepare" ]; then "$prepare"; fi
  wb "$@"
  pid=$RB_PID code=$RB_EXIT out=$RB_OUT from=$WB_FROM
  if [ ${#first[@]} -gt 0 ]; then "${first[@]}"; fi
  cd "$FRESH_TREE"
  if [ "$SERVICE" = 1 ]; then mapfile -t envs < <(svc_env "$FRESH_TREE"); fi
  build_spec "$@"
  build LAKE_RESIDENT=0 "LAKE_CACHE_DIR=$fresh/cache" "LAKE_RESIDENT_WATCH_LOG=$fresh/watch.jsonl" \
    "LAKE_LINK_CARRY_LOG=$fresh/carry.jsonl" "${envs[@]}" "${BUILD_ENVS[@]}" -- "${BUILD_ARGS[@]}"
  cd "$here"
  echo "--- the fresh build of $FRESH_TREE (exit $RB_EXIT)"
  cat "$RB_OUT"
  expect_local "$RB_PID" off
  FRESH_EXIT=$RB_EXIT FRESH_OUT=$RB_OUT
  RB_PID=$pid RB_EXIT=$code RB_OUT=$out WB_FROM=$from
  [ "$FRESH_EXIT" = "$RB_EXIT" ] || fail "$CASE: the build exited $RB_EXIT, a fresh Lake's build of the same tree $FRESH_EXIT"
  # same.py reads the service log's name from its own environment, never the build's (a new variable is a new key).
  test_cmd env "SAME_REMOTE_LOG=${SVC_LOG:-remote.jsonl}" "$PYTHON" "$RESIDENT_TEST_DIR/same.py" "$TREE" "$FRESH_TREE" \
    "$RB_OUT" "$FRESH_OUT" "${flags[@]}"
}
# against_here [--first 'CMD ARG ...'] [NAME=VALUE ...] -- ARGS: for a build that writes nothing (`--no-build`): builds
# the tree in the case's process (`wb`), runs CMD as against_fresh does, then builds the same tree with a fresh Lake
# (LAKE_RESIDENT=0, `reason: off`), and holds the two equal: the same exit, and (same.py --jobs-only) the same job lines.
# The fresh Lake reads the tree's stamp files as the process's check reads them; in a copy (new inodes and status-change
# times) no record matches its file's identity. RB_* stay the case's build's.
against_here() {
  local -a first=()
  local pid code out from
  if [ "${1:-}" = --first ]; then read -r -a first <<<"$2"; shift 2; fi
  settle
  wb "$@"
  pid=$RB_PID code=$RB_EXIT out=$RB_OUT from=$WB_FROM
  if [ ${#first[@]} -gt 0 ]; then "${first[@]}"; fi
  settle
  build_spec "$@"
  build LAKE_RESIDENT=0 "LAKE_RESIDENT_WATCH_LOG=$CASE_DIR/fresh-here.jsonl" "${BUILD_ENVS[@]}" -- "${BUILD_ARGS[@]}"
  echo "--- the fresh build of $TREE (exit $RB_EXIT)"
  cat "$RB_OUT"
  expect_local "$RB_PID" off
  FRESH_EXIT=$RB_EXIT FRESH_OUT=$RB_OUT
  RB_PID=$pid RB_EXIT=$code RB_OUT=$out WB_FROM=$from
  [ "$FRESH_EXIT" = "$RB_EXIT" ] || fail "$CASE: the build exited $RB_EXIT, a fresh Lake's build of the same tree $FRESH_EXIT"
  test_cmd "$PYTHON" "$RESIDENT_TEST_DIR/same.py" "$TREE" "$TREE" "$RB_OUT" "$FRESH_OUT" --jobs-only
}
# job_fields FILE: FILE less each job line's own counter and time. A job line starts with its mark and its counter
# (`^\S+ \[i/n\]`); its `[i/n]` follows the mark, and its ` (t)` is the line's last field,
# printed only where the job had build time (`Build/Run.lean:205-206`). Counter-like or time-like text in a warning or
# a caption stays. A fresh Lake numbers a job in the order its monitor's scans see jobs finish (`Monitor.scanJobs`),
# which the machine's load decides; the process's kept jobs are finished when they are registered.
job_fields() {
  sed -E -e '/^[^ ]+ \[[0-9]+\/[0-9]+\]/{s/^([^ ]+) \[[0-9]+\/[0-9]+\]/\1/;s/ \([0-9.]+m?s\)$//;}' "$1"
}
# same_output: the case's build printed what the fresh build printed, less each job line's counter and time and the
# trees' paths; the final line keeps the job count
same_output() {
  test_exp "$(job_fields "$RB_OUT" | sed -e "s|$CASE_DIR/||g")" = \
    "$(job_fields "$FRESH_OUT" | sed -e "s|$(dirname "$FRESH_TREE")/||g")"
}

# --- The client's line ---

# lw WATCH [REUSED [CHECKED [TARGET]]]: the last build's line gives `watch` WATCH, `refetchedKeys` 0 and, where given
# and not `-`, the counts; with the process off, a local line's `watch: off` and 0 for the four counts
lw() {
  local p=$RB_PID f
  if ! resident_on; then
    wexp "client $p: watch" "$(rfield "$p" watch)" off
    for f in reusedModules checkedModules targetModules refetchedKeys; do wexp "client $p: $f" "$(rfield "$p" "$f")" 0; done
    return 0
  fi
  wexp "client $p: watch" "$(rfield "$p" watch)" "$1"
  wexp "client $p: refetchedKeys" "$(rfield "$p" refetchedKeys)" 0
  if [ -n "${2:-}" ] && [ "$2" != - ]; then wexp "client $p: reusedModules" "$(rfield "$p" reusedModules)" "$2"; fi
  if [ -n "${3:-}" ] && [ "$3" != - ]; then wexp "client $p: checkedModules" "$(rfield "$p" checkedModules)" "$3"; fi
  if [ -n "${4:-}" ] && [ "$4" != - ]; then wexp "client $p: targetModules" "$(rfield "$p" targetModules)" "$4"; fi
}

# show_build PID [OBJ]: client PID's `watch`, `newProcess`, `reloaded` and builder, each of its lines in the client log
# (with `at`, the line's time in ms), and where given the `watch`, named paths and modules of its watch log object OBJ
show_build() {
  echo "client $1: watch $(rfield "$1" watch), newProcess $(rfield "$1" newProcess), reloaded $(rfield "$1" reloaded)," \
    "builder $(rfield "$1" builderPid); its client lines:"
  jq -c --argjson p "$1" 'select(.clientPid == $p)' "$RLOG" 2>/dev/null || true
  if [ -n "${2:-}" ]; then
    echo "client $1: its watch log object: $(jq -c '{watch, named, namedCount, modules}' <<<"$2" 2>/dev/null)"
  fi
}
# prev_build PID: the client pid of the build before client PID's that the client log gives the same builder, if any
prev_build() {
  [ -f "$RLOG" ] || return 0
  jq -rs --argjson p "$1" '[.[] | select(.phase != "start")] as $l
    | ($l | map(.clientPid == $p) | rindex(true)) as $i
    | if $i == null or $l[$i].builderPid == null then empty
      else $l[$i].builderPid as $b | [$l[:$i][] | select(.builderPid == $b)] | last | .clientPid // empty end' \
    "$RLOG" 2>/dev/null || true
}
# config_state DIR: the files of the workspace DIR whose change ends its process (`Server.watchedFiles`), each one that
# exists as a line `<name> <device> <inode> <size> <modification time> <change time>`
config_state() {
  (cd "$1" && stat -L -c '%n %d %i %s %y %z' lakefile.lean lakefile.toml lake-manifest.json lean-toolchain) \
    2>/dev/null || true
}
# keep_builder: where a resident process ran the last build (client RB_PID), keeps what `show_ended` reads if a later
# build of the case starts a new process: the process's record and the state of its workspace's configuration files,
# as they are just after the build
keep_builder() {
  local b rec
  # A local build's line names the client itself as its builder
  if [ "$(rfield "$RB_PID" handled)" != resident ]; then return 0; fi
  b=$(builder_of "$RB_PID")
  BEFORE[$RB_PID]=$LAST_BUILD
  LAST_BUILD=$RB_PID
  rec=$(resident_record "$b") || return 0
  RECS[$RB_PID]=$(cat "$rec" 2>/dev/null) || return 0
  CONFIGS[$RB_PID]=$(config_state "$(jq -r '.workspace' <<<"${RECS[$RB_PID]}" 2>/dev/null)")
}
# show_ended PID: client PID's build started a new process. Where the case has a resident build before it, prints what
# shows why that build's process ended: that build's state (`show_build`), whether its process runs, its exit status
# file (a process that ends itself leaves none), each file of its Lake build and of its workspace's configuration that
# is not as `keep_builder` kept it (a process ends at such a change), and its key and memory reading beside the new
# process's
show_ended() {
  local p=$1 old=${BEFORE[$1]-$LAST_BUILD} b rec new id state
  if [ -z "$old" ] || [ "$old" = "$p" ]; then return 0; fi
  b=$(builder_of "$old") rec=${RECS[$old]:-}
  echo "--- client $p's build started a new process; the case's resident build before it: client $old's, in process $b"
  show_build "$old" "${WOBJS[$old]:-}"
  if [ -z "$rec" ]; then
    echo "process $b: no record of it was there to keep after client $old's build"
    return 0
  fi
  id=$(jq -r '.id' <<<"$rec")
  if proc_alive "$b" "$(jq -r '.startTime' <<<"$rec")"; then state=runs; else state='has ended'; fi
  echo "process $b $state; its exit status file $LAKE_RESIDENT_DIR/$id.exit:" \
    "$(cat "$LAKE_RESIDENT_DIR/$id.exit" 2>/dev/null || echo none)"
  new=${RECS[$p]:-}
  if [ -z "$new" ]; then new=$(cat "$(resident_record "$(builder_of "$p")")" 2>/dev/null); fi
  "$PYTHON" -c 'import json, os, sys
b, old, nb, new = sys.argv[1], json.loads(sys.argv[2]), sys.argv[3], json.loads(sys.argv[4] or "{}")
names = ("dev", "ino", "size", "mtime", "ctime")
show = lambda v: " ".join("%s %s" % nv for nv in zip(names, v))
files, lines = old.get("lakeBuild") or [], []
for f in files:
    was = [f.get(n) for n in names]
    try:
        s = os.stat(f["path"])
    except OSError as e:
        lines.append("  %s: %s; its record: %s" % (f["path"], e.strerror, show(was)))
        continue
    now = [s.st_dev, s.st_ino, s.st_size, s.st_mtime_ns, s.st_ctime_ns]
    if now != was:
        differs = ", ".join(n for n, x, y in zip(names, was, now) if x != y)
        lines.append("  %s: %s differs; its record: %s; now: %s, links %d"
                     % (f["path"], differs, show(was), show(now), s.st_nlink))
print("process %s: of the %d files of its Lake build, %d are not as its record gives them%s"
      % (b, len(files), len(lines), " (S2 ends a process whose Lake build changes):" if lines else ""))
for line in lines:
    print(line)
key = lambda r: "keyHash %s, memory %s" % (r.get("keyHash"), json.dumps(r.get("memory")))
print("process %s: %s" % (b, key(old)))
same = "the same key" if new.get("keyHash") == old.get("keyHash") else "another key"
print("process %s, the new one: %s" % (nb, "%s (%s)" % (key(new), same) if new else "no record"))' \
    "$b" "$rec" "$(builder_of "$p")" "$new"
  state=$(config_state "$(jq -r '.workspace' <<<"$rec")")
  if [ "$state" = "${CONFIGS[$old]:-}" ]; then
    echo "process $b: its workspace's configuration files are as they were after client $old's build:"
  else
    echo "process $b: its workspace's configuration files after client $old's build:"
    printf '%s\n' "${CONFIGS[$old]:-}"
    echo "and now:"
  fi
  printf '%s\n' "$state"
}
# show_failed_build: once for each build that a watch assertion fails on (client RB_PID), the state of the previous
# build of its process, where the client log has one, and its own (`show_build`): what started each build, a fallback's
# reason as `watch`, a new process or a reload; and for a build that started a new process, `show_ended`
show_failed_build() {
  local p=${RB_PID:-} prev
  if [ -z "$p" ] || [ -n "${SHOWN[$p]:-}" ]; then return 0; fi
  SHOWN[$p]=1
  prev=$(prev_build "$p")
  echo "--- the build of client $p, which a watch assertion fails on; the previous build of its process: ${prev:-none}"
  if [ -n "$prev" ]; then show_build "$prev" "${WOBJS[$prev]:-}"; fi
  show_build "$p" "${WOBJS[$p]:-}"
  # A report only: no failure in it ends the case
  if [ "$(rfield "$p" newProcess)" = true ]; then show_ended "$p" || true; fi
}

# --- The watch log ---

# wobj: WOBJ, the watch log's `build` object of the last build (`{}` where there is none), read once the process reads
# idle; a stopped build's small object, which a later build writes at its stop, is not one; nothing with the process
# off
wobj() {
  resident_on || return 0
  if [ "${WOBJ_FOR:-}" != "$RB_PID" ]; then
    # Kept for a failure's report only: no failure in it ends the case
    keep_builder || true
    settle
    WOBJ=
    if [ -f "$LAKE_RESIDENT_WATCH_LOG" ]; then
      WOBJ=$(tail -c +$((WB_FROM + 1)) "$LAKE_RESIDENT_WATCH_LOG" |
        jq -c -s 'map(select(.kind == "build" and (.stopped | not))) | .[0] // empty' 2>/dev/null) || WOBJ=
    fi
    if [ -z "$WOBJ" ]; then
      wfail "client $RB_PID: the watch log $LAKE_RESIDENT_WATCH_LOG has no build object for this build"
      WOBJ='{}'
    fi
    WOBJ_FOR=$RB_PID
    WOBJS[$RB_PID]=$WOBJ
  fi
}
# wq FILTER: jq FILTER (raw output) of the last build's watch log object
wq() { jq -r "$1" <<<"$WOBJ" 2>/dev/null || echo "(jq failed)"; }
# wmod MODULE OUTCOME [REASON]: the last build's watch log gives MODULE the outcome OUTCOME (`reused`, `checked` or
# `built`; `dirty` for either of the last two) and, where given, the first reason REASON
wmod() {
  resident_on || return 0
  wobj
  local got reason
  got=$(jq -r --arg m "$1" '[.modules[]? | select(.module == $m)] | .[0].outcome // "none"' <<<"$WOBJ" 2>/dev/null) ||
    got=none
  reason=$(jq -r --arg m "$1" '[.modules[]? | select(.module == $m)] | .[0].reason // "none"' <<<"$WOBJ" 2>/dev/null) ||
    reason=none
  if [ "$2" = dirty ]; then
    if [ "$got" != checked ] && [ "$got" != built ]; then wfail "client $RB_PID: module $1: want checked or built, got $got"; fi
  else
    wexp "client $RB_PID: module $1's outcome" "$got" "$2"
  fi
  if [ "$2" = reused ]; then
    wexp "client $RB_PID: module $1's keysRun" \
      "$(jq -r --arg m "$1" '[.modules[]? | select(.module == $m)] | .[0].keysRun' <<<"$WOBJ")" 0
  fi
  if [ -n "${3:-}" ]; then wexp "client $RB_PID: module $1's reason" "$reason" "$3"; fi
}
# wreused MODULE ...: the last build's watch log gives each MODULE `reused`
wreused() { local m; for m in "$@"; do wmod "$m" reused; done; }
# wall_reused COUNT: the last build's watch log gives COUNT modules, each `reused`, `tableMismatch` 0
wall_reused() {
  resident_on || return 0
  wobj
  wexp "client $RB_PID: modules in the watch log" "$(wq '[.modules[]?] | length')" "$1"
  wexp "client $RB_PID: modules not reused" "$(wq '[.modules[]? | select(.outcome != "reused")] | length')" 0
  wexp "client $RB_PID: modules with a nonzero or missing keysRun" \
    "$(wq '[.modules[]? | select(.keysRun != 0)] | length')" 0
  wexp "client $RB_PID: tableMismatch" "$(wq '.tableMismatch')" 0
}
# wunit SUFFIX REASON: the last build's watch log gives a unit whose key ends with SUFFIX the reason REASON (`clean`:
# no such unit)
wunit() {
  resident_on || return 0
  wobj
  local got
  got=$(jq -r --arg s "$1" '[.units[]? | select(.key | endswith($s))] | .[0].reason // "clean"' <<<"$WOBJ" 2>/dev/null) ||
    got=none
  wexp "client $RB_PID: unit *$1's reason" "$got" "$2"
}
# wnamed PATH [BY]: the last build's watch log names PATH (by BY: `watch` or `stat`)
wnamed() {
  resident_on || return 0
  wobj
  local got
  got=$(jq -r --arg p "$1" '[.named[]? | select(.path == $p)] | .[0].by // "none"' <<<"$WOBJ" 2>/dev/null) || got=none
  if [ -n "${2:-}" ]; then wexp "client $RB_PID: named $1, by" "$got" "$2"
  elif [ "$got" = none ]; then wfail "client $RB_PID: the watch log does not name $1"; fi
}
# wtable: the last build's watch log gives `tableMismatch` 0, as every case's builds must
wtable() {
  resident_on || return 0
  wobj
  wexp "client $RB_PID: tableMismatch" "$(wq '.tableMismatch')" 0
  wexp "client $RB_PID: watch value in the watch log" "$(wq '.watch')" "$(rfield "$RB_PID" watch)"
}
# wbranch SUFFIX BRANCH: the last build's watch log gives the `extraDep` key ending with SUFFIX the branch BRANCH
wbranch() {
  resident_on || return 0
  wobj
  wexp "client $RB_PID: buildCache of *$1" \
    "$(jq -r --arg s "$1" '[.buildCache[]? | select(.key | endswith($s))] | .[0].branch // "none"' <<<"$WOBJ" 2>/dev/null)" "$2"
}
# wpub: WPUB, the `published` line of the walk that the last build started (its first after that build's start in the
# watch log, which a case reads once the watch is `on`), else `{}` with a recorded failure; nothing with the process off
wpub() {
  WPUB='{}'
  resident_on || return 0
  WPUB=$(tail -c +$((WB_FROM + 1)) "$LAKE_RESIDENT_WATCH_LOG" 2>/dev/null |
    jq -c -s 'map(select(.kind == "setup" and .step == "published")) | .[0] // empty' 2>/dev/null) || WPUB=
  if [ -z "$WPUB" ]; then
    WPUB='{}'
    wfail "client $RB_PID: the watch log has no published line of a walk after this build"
  fi
}
# walk_count: WALK_LSTATS, the `walkLstats` of the walk that the last build started (`wpub`; `none` where its line gives
# none), and WALK_ENTRIES, the count of the entries (`ls -A`) of the directories of its `watches`, read now: the entries
# that its walk listed, where nothing changed them since; `none` and 0 with the process off
walk_count() {
  local d n
  WALK_LSTATS=none WALK_ENTRIES=0
  resident_on || return 0
  wpub
  WALK_LSTATS=$(jq -r '.walkLstats // "none"' <<<"$WPUB")
  while IFS= read -r d; do
    n=$(ls -A -- "$d" | wc -l) || true
    WALK_ENTRIES=$((WALK_ENTRIES + n))
  done < <(jq -r '.watches[]?.path' <<<"$WPUB")
}
# walk_digest: the case's watch log, its paths less the case's directory: one line for each build object, its `watch`,
# its named paths with their `by` (sorted) and each module's outcome and reason, and one for each walk's `published`
# line, its `watches` with their source flags, `watchCount` and `links`; nothing with the process off
walk_digest() {
  resident_on || return 0
  settle >&2
  jq -c --arg d "$CASE_DIR/" --arg r "$(realpath "$CASE_DIR")/" '
    def rel: if startswith($r) then .[($r | length):] elif startswith($d) then .[($d | length):] else . end;
    if .kind == "build" then
      {watch, named: ([.named[]? | "\(.path | rel) \(.by)"] | sort),
        modules: [.modules[]? | "\(.module) \(.outcome) \(.reason)"]}
    elif .kind == "setup" and .step == "published" then
      {watches: [.watches[]? | "\(.path | rel) \(.source)"], watchCount, links: [.links[]? | rel]}
    else empty end' "$LAKE_RESIDENT_WATCH_LOG"
}

# --- Status ---

# rstatus [NAME=VALUE ...] [-- ARG ...]: `lake resident status [ARG ...]` here, ended after 30 s; sets ST_OUT and
# ST_EXIT
rstatus() {
  local -a envs=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done
  [ "${1:-}" = -- ] && shift
  set +e
  ST_OUT=$(env "${envs[@]}" timeout 30 "$LAKE" resident status "$@" 2>&1)
  ST_EXIT=$?
  set -e
  echo "lake resident status $*: exit $ST_EXIT, output:"
  printf '%s\n' "$ST_OUT"
}
# status_counts: the first line of ST_OUT as `<jobResults> <storeEntries>`, or nothing
status_counts() {
  if [[ $(head -n 1 <<<"$ST_OUT") =~ ^jobResults=([0-9]+)\ storeEntries=([0-9]+)\ builds=[0-9]+\ buildCap=[0-9]+$ ]]; then
    echo "${BASH_REMATCH[1]} ${BASH_REMATCH[2]}"
  fi
}
# status_off: with the process off, no process answers: exit 1, no output
status_off() {
  [ "$ST_EXIT" = 1 ] && [ -z "$ST_OUT" ] || fail "$CASE: with the process off, status must exit 1 and print nothing"
}
# watch_phase VALUE STOP...: waits (at most 60 s) until the status reply's `watch` (`watch_value`) reads VALUE, as rule
# 10 gives it while a hold stops its walk or its check; a reading of a STOP value, which the hold rules out, ends the
# wait at once. Either failure is recorded; nothing with the process off
watch_phase() {
  local want=$1 deadline v s
  shift
  resident_on || return 0
  deadline=$(($(now_ms) + 60000))
  while :; do
    v=$(watch_value)
    [ "$v" != "$want" ] || return 0
    for s in "$@"; do
      if [ "$v" = "$s" ]; then wfail "status's watch: want $want, got $v"; return 0; fi
    done
    if [ "$(now_ms)" -ge "$deadline" ]; then wfail "status's watch: want $want within 60 s, got $v"; return 0; fi
    sleep 0.2
  done
}

# --- Files ---

# olean MODULE [TREE]: the path of MODULE's `.olean` in TREE (default the case's tree)
olean() { printf '%s/.lake/build/lib/lean/%s.olean\n' "${2:-$TREE}" "${1//.//}"; }
# append_byte FILE: changes FILE in place (its inode stays) by one more byte
append_byte() { chmod u+w "$1"; printf 'x' >> "$1"; }
# lake_shared_lib: the shared library of the Lake under test (`LakeInstall.sharedLib`), the first that exists beside it:
# lib/lean/libLake (a link to the library that `lake build` built in tests/lake), lib/lean/liblake_Lake (named as
# `lake build` names the Lake library's shared facet), lib/liblake_Lake (a `lake build` in
# tests/lake with no such link); else lib/lean/libLake_shared of a Lake that lies beside its Lean (`LakeInstall.ofLean`,
# as CI's stage1); else lib/lean/libLake
lake_shared_lib() {
  local bin prefix f
  bin=$(dirname "$(realpath "$(command -v "$LAKE")")")
  prefix=$(dirname "$bin")
  for f in lib/lean/libLake lib/lean/liblake_Lake lib/liblake_Lake; do
    if [ -f "$prefix/$f.$SHARED_LIB_EXT" ]; then
      printf '%s\n' "$prefix/$f.$SHARED_LIB_EXT"
      return 0
    fi
  done
  if [ -x "$bin/lean" ]; then
    printf '%s\n' "$prefix/lib/lean/libLake_shared.$SHARED_LIB_EXT"
  else
    printf '%s\n' "$prefix/lib/lean/libLake.$SHARED_LIB_EXT"
  fi
}

# shared_trees [PACKAGE [OVERLAY]]: two trees on the case's Lake cache (the artifact cache on): a fresh Lake builds the
# case's tree, which fills the cache, and then a second tree (CASE_DIR/second, a copy of the same sources), which
# restores the same outputs from the cache with Lake, recording its links in its link record
shared_trees() {
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  copy_fixture "$CASE_DIR/second" "${1:-plain}" "${2:-}"
  # A chmod updates ctime even where the mode already matches
  if [ -z "${2:-}" ]; then chmod -R u+w "$CASE_DIR/second"; fi
  local_build --
  (cd "$CASE_DIR/second" && local_build --)
  test_exp -s "$(olean W.A "$CASE_DIR/second")"
  test_exp "$(olean W.A)" -ef "$(olean W.A "$CASE_DIR/second")"
  SECOND_KEY=$(rkey "$CASE_DIR/second")
  have_record "$LAKE_CACHE_DIR/links/$SECOND_KEY.jsonl" || true
}
# have_record FILE: FILE (a file of a tree's link record, which Lake writes with the process off too)
# exists; else a recorded failure, and the caller skips what it would do to it
have_record() {
  if [ -f "$1" ]; then return 0; fi
  wfail "no link record $1"
  mkdir -p "$(dirname "$1")"
  return 1
}
# in_second CMD ...: runs CMD in the second tree
in_second() { (cd "$CASE_DIR/second" && "$@"); }
# restart_process: stops the case's process; the next build starts a new one
restart_process() {
  stop_residents
  WB_FIRST=0
}
# hold_lock FILE: holds `flock` on FILE in the background until CASE_DIR/release exists; returns once it holds it
hold_lock() {
  rm -f "$CASE_DIR/release" "$CASE_DIR/held"
  "$PYTHON" -c 'import fcntl, os, sys, select
f = open(sys.argv[1], "a")
fcntl.flock(f, fcntl.LOCK_EX)
open(sys.argv[2], "w").close()
r, w = os.pipe()
while not os.path.exists(sys.argv[3]):
    select.select([r], [], [], 0.05)' "$1" "$CASE_DIR/held" "$CASE_DIR/release" &
  LOCK_PID=$!
  track_bg "$LOCK_PID"
  wait_file "$CASE_DIR/held" 30 || fail "$CASE: could not hold the lock $1"
}
release_lock() {
  touch "$CASE_DIR/release"
  wait "$LOCK_PID" 2>/dev/null || true
}

# ============================================================================================================
# The watch, the reuse, and its fallbacks (plain: libraries W, with W, W.A, W.B importing W.A, W.C, and Warn,
# whose module warns; a TOML package with no key that is a function of the lakefile)
# ============================================================================================================

# The bindings of the watch work in this build of Lake: on Linux the watch is not `unavailable`, and it reaches `on`.
# The background walk runs after the first build, so it watches the root's `.lake/build` that the first build made,
# and the build after the watch is `on` is no `gap`.
case_available() {
  enter plain
  wb0 --
  if resident_on; then
    [ "$(rfield "$RB_PID" watch)" != unavailable ] || wfail "client $RB_PID: the watch is unavailable on Linux"
  fi
  lw first 0
  wait_watch_on
  wb0 --
  lw on - -
}

# The watch-on counterpart of residentReuse's noChange: the second build of the process reuses every module,
# with a fresh no-change build's job lines and outputs.
case_noChange() {
  enter plain
  warm --
  against_fresh --
  lw on 5 0 0
}

# A no-change build of a package with no key that is not kept: every module reused, `targetModules: 0`,
# `tableMismatch: 0`.
case_plainHit() {
  enter plain
  warm --
  against_fresh --
  lw on 5 0 0
  wall_reused 5
}

# The second no-change build prints what a fresh no-change build prints, less the times and each line's job counter
# (`job_fields`), with its replayed warning and its job count.
case_console() {
  enter plain
  warm --
  against_fresh --
  same_output
  match_text 'declaration uses `sorry`' "$RB_OUT"
  lw on 5 0
}

# same_output on fixture outputs: two outputs that differ only in their job lines' counters and times are the same;
# counter-like or time-like text added to a replayed warning or a caption is a difference. A caption's ` (5ms)` stands
# mid-caption or on a job line with its own time, since a job line ending in ` (5ms)` with no time reads as its time.
case_sameOutputFields() {
  CASE_DIR=$WORK/$CASE
  FRESH_TREE=$CASE_DIR/fresh-1/tree
  RB_OUT=$CASE_DIR/resident.out FRESH_OUT=$CASE_DIR/fresh.out
  mkdir -p "$FRESH_TREE"
  local warn='warning: Warn.lean:3:8: declaration uses `sorry`' last='Build completed successfully (13 jobs).'
  printf '%s\n' '⚠ [8/13] Replayed Warn' "$warn" '✔ [9/13] Built W.B (1.2s)' "$last" > "$FRESH_OUT"
  printf '%s\n' '⚠ [11/13] Replayed Warn' "$warn" '✔ [12/13] Built W.B (91ms)' "$last" > "$RB_OUT"
  same_output || fail "$CASE: outputs that differ only in their job lines' counters and times differ"
  local -a changed=(
    "⚠ [11/13] Replayed Warn|$warn [1/2]|✔ [12/13] Built W.B (91ms)"
    "⚠ [11/13] Replayed Warn|$warn (5ms)|✔ [12/13] Built W.B (91ms)"
    "⚠ [11/13] Replayed Warn [1/2]|$warn|✔ [12/13] Built W.B (91ms)"
    "⚠ [11/13] Replayed (5ms) Warn|$warn|✔ [12/13] Built W.B (91ms)"
    "⚠ [11/13] Replayed Warn|$warn|✔ [12/13] Built W.B (5ms) (91ms)"
  )
  local c
  for c in "${changed[@]}"; do
    { tr '|' '\n' <<<"$c"; echo "$last"; } > "$RB_OUT"
    if same_output; then fail "$CASE: an output whose warning or caption gained a counter or a time is the same"; fi
  done
}

# The process killed, a source edited, a new process: its first build logs `watch: first` and checks every module, and
# the background walk starts after that build's `exit` frame.
case_restart() {
  enter plain
  warm --
  if resident_on; then
    kill -KILL "$BUILDER"
    wait_gone "$BUILDER" 5
  fi
  put W/A.lean 'def a : Nat := 2\n'
  against_fresh --
  lw first 0
  if resident_on; then test_exp "$(rfield "$RB_PID" newProcess)" = true; fi
  walk_after_exit
}

# A write from a process in another session names the module; then a `touch` from another session.
case_otherProcess() {
  enter plain
  warm --
  setsid sh -c "printf 'def a : Nat := 2\n' > W/A.lean"
  against_fresh --
  lw on 2 3
  wmod W.A dirty named
  wmod W.B dirty above
  wmod W dirty above
  wreused W.C Warn
  setsid touch W/C.lean
  against_fresh --
  lw on - -
  wmod W.C dirty named
  wreused Warn
}

# An editor's rename over a source names its module.
case_renameOver() {
  enter plain
  warm --
  printf 'def a : Nat := 2\n' > W/.A.lean.new
  mv W/.A.lean.new W/A.lean
  against_fresh --
  lw on 2 3
  wmod W.A dirty named
  wreused W.C Warn
}

# An edit of a leaf: the leaf and its importer are checked, every other module reuses.
case_editLeaf() {
  enter plain
  warm --
  put W/C.lean 'def c : Nat := 4\n'
  against_fresh --
  lw on 3 2
  wmod W.C dirty named
  wmod W dirty above
  wreused W.A W.B Warn
}

# An edit of an imported module: it and its importers are checked, every other module reuses.
case_editImported() {
  enter plain
  warm --
  put W/A.lean 'def a : Nat := 2\n'
  against_fresh --
  lw on 2 3
  wmod W.A dirty named
  wmod W.B dirty above
  wmod W dirty above
  wreused W.C Warn
}

# A build started at once after the write checks the module, which the drain at the build's start gives (a drain on
# the timer alone would miss it).
case_editThenBuild() {
  enter plain
  warm --
  put W/C.lean 'def c : Nat := 4\n'
  wb0 --
  lw on 3 2
  wmod W.C dirty named
  wreused W.A W.B Warn
  put W/C.lean 'def c : Nat := 5\n'
  against_fresh --
  wmod W.C dirty named
}

# An `.olean` removed by another process names its module, which the build restores as a fresh Lake does.
case_outputRemoved() {
  enter plain
  warm --
  rm "$(olean W.A)"
  against_fresh --
  test_exp -s "$(olean W.A)"
  lw on - -
  wmod W.A dirty named
  wreused W.C Warn
}

# The artifact cache on: a module's cache entry, then every mapping of the cache's outputs directory, removed by
# another process: the next build restores or builds as a fresh Lake does.
case_cacheEntryRemoved() {
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  enter plain
  warm --
  wb0 --
  local entry
  entry=$(find "$LAKE_CACHE_DIR" -type f -samefile "$(olean W.A)" | head -n 1)
  [ -n "$entry" ] || fail "$CASE: W.A's .olean has no cache entry"
  rm "$entry"
  against_fresh --
  lw on - -
  wmod W.A dirty named
  wreused W.C Warn
  wb0 --
  find "$LAKE_CACHE_DIR/outputs" -type f -name '*.json' -delete
  against_fresh --
  lw on 0 -
}

# A new `.lean` file under a source root names the library's module set: the next build runs `W:modules` again and
# builds the new module; the other modules reuse.
case_newModule() {
  enter plain
  warm --
  put W/New.lean 'def new : Nat := 1\n'
  against_fresh --
  lw on 5 1
  wmod W.New built
  wunit 'W:modules' named
  wreused W W.A W.B W.C Warn
}

# A module's source removed: the build fails as a fresh Lake's does; the modules that do not depend on it reuse.
case_deletedModule() {
  enter plain
  warm --
  rm W/C.lean
  against_fresh --
  test_exp "$RB_EXIT" != 0
  lw on - -
  wunit 'W:modules' named
  wreused W.A W.B Warn
}

# Paths that no module's check reads name nothing: the next build reuses every module.
case_otherPaths() {
  enter plain
  warm --
  mkdir -p .jj .codegraph
  put .jj/op 'x\n'
  put .codegraph/index 'x\n'
  put notes.txt 'a note\n'
  put W/.A.lean.swp 'x\n'
  put 'W/A.lean~' 'def a : Nat := 9\n'
  against_fresh --
  lw on 5 0 0
  wall_reused 5
}

# named_output MODULE FILE: the last build checks MODULE as `named`, and names FILE (one of its files) by the watch's
# event
named_output() { wmod "$1" dirty named; wnamed "$2" watch; }
# named_new MODULES MODULE FILE: the last build names the library key MODULES (`<lib>:modules`), builds the new module
# MODULE, and names its source FILE by the watch's event
named_new() { wunit "$1" named; wmod "$2" built; wnamed "$3" watch; }

# An executable root outside all libraries, and a collision where the library's W.A must win over an executable's
# W.A with another source directory. Each mutation names Main and its link keys before the fresh comparison.
case_exeRootOutput() {
  enter plain
  printf '\n[[lean_exe]]\nname = "app"\nroot = "Main"\n\n[[lean_exe]]\nname = "collision"\nroot = "W.A"\nsrcDir = "exe"\n' >> lakefile.toml
  put Main.lean 'import W.A\n\ndef main : IO Unit := IO.println a\n'
  mkdir -p exe/W
  put exe/W/A.lean 'this is not the library source\n'
  warm -- app
  place_expect "$TREE/W/A.lean" "module W.A"
  place_expect "$(olean W.A)" "module W.A"
  rm "$(olean Main)"
  against_fresh --first named_exe_output -- app
  test_exp -s "$(olean Main)"
  wb0 -- app
  cp "$(olean Main)" "$CASE_DIR/Main.olean"
  printf x >> "$CASE_DIR/Main.olean"
  mv "$CASE_DIR/Main.olean" "$(olean Main)"
  against_fresh --first named_exe_output -- app
}
named_exe_output() {
  named_output Main "$(olean Main)"
  local f
  for f in linkInfoExport linkInfoNoExport dynlib; do wunit "Main:$f" named; done
}
# place_expect PATH 'KIND VALUE': the status placement's owner or class, not its prose reason
place_expect() {
  printf '%s\n' "$1" > "$CASE_DIR/one-place.txt"
  rstatus -- --place "$CASE_DIR/one-place.txt"
  if ! resident_on; then status_off; return 0; fi
  wexp "status --place's exit" "$ST_EXIT" 0
  wexp "--place $1" "$(awk -F '\t' '{print $2 " " $3}' <<<"$ST_OUT")" "$2"
  if [[ $2 == "none "* ]]; then
    wexp "--place $1 has a reason" "$(awk -F '\t' '{print (length($4) > 0)}' <<<"$ST_OUT")" 1
  fi
}

# Both recursive constructors cover W, through overlapping libraries. Hidden directories already present, created
# later and moved in populated must be watched; root hidden directories and the .one-only branch must not be.
case_hiddenGlobModule() {
  enter plain
  put lakefile.toml 'name = "watch"\ndefaultTargets = ["W", "Warn", "Overlap", "Only"]\n\n[[lean_lib]]\nname = "W"\nglobs = ["W.*"]\n\n[[lean_lib]]\nname = "Warn"\n\n[[lean_lib]]\nname = "Overlap"\nroots = []\nglobs = ["W.+"]\n\n[[lean_lib]]\nname = "Only"\n'
  mkdir -p W/.wip Only/.wip .git .editor "$CASE_DIR/outside/.incoming/.nested"
  put W/.wip/Old.lean 'def oldHidden : Nat := 1\n'
  put Only.lean 'def only : Nat := 1\n'
  put Only/.wip/Unused.lean 'this is not a module of Only\n'
  put "$CASE_DIR/outside/.incoming/.nested/M.lean" 'def movedHidden : Nat := 1\n'
  warm --
  source_watch "$TREE/W/.wip" 1
  source_watch "$TREE/Only/.wip" 0
  source_watch "$TREE/.git" 0
  source_watch "$TREE/.editor" 0
  put W/.Hid.lean 'def hid : Nat := 1\n'
  against_fresh --first "hidden_new W.«.Hid» $TREE/W/.Hid.lean" --
  put W/.wip/Old.lean 'def oldHidden : Nat := 2\n'
  against_fresh --first "hidden_edit W.«.wip».Old $TREE/W/.wip/Old.lean" --
  mkdir -p W/.created/.nested
  put W/.created/.nested/M.lean 'def createdHidden : Nat := 1\n'
  against_fresh --first "hidden_new W.«.created».«.nested».M $TREE/W/.created/.nested/M.lean" --
  mv "$CASE_DIR/outside/.incoming" W/.moved
  against_fresh --first "hidden_new W.«.moved».«.nested».M $TREE/W/.moved/.nested/M.lean" --
  against_fresh --
  against_fresh --
  wall_reused 10
}
source_watch() {
  resident_on || return 0
  wpub
  wexp "source watches for $1" \
    "$(jq -r --arg p "$1" '[.watches[]? | select(.source and .path == $p)] | length' <<<"$WPUB")" "$2"
}
hidden_new() { named_new W:modules "$1" "$2"; wunit Overlap:modules named; }
hidden_edit() {
  named_output "$1" "$2"
  wunit W:modules named
  wunit Overlap:modules named
}

# A recursive glob whose base is anonymous or reached through a hidden component cannot rely on the ordinary
# source-root watches. Each start logs its scoped rescan and names its modules key; Fixed remains reusable.
case_anonymousGlob() { steps_scoped_glob anonymous; }
case_hiddenBaseGlob() { steps_scoped_glob hidden; }
steps_scoped_glob() {
  local root prefix glob file
  enter plain
  rm -rf W W.lean Warn.lean lakefile.toml
  if [ "$1" = anonymous ]; then
    root=anon/.wip prefix='«.wip»' glob='.submodules .anonymous'
    mkdir -p anon/.wip
  else
    root=anon/.base prefix='«.base»' glob='.andSubmodules (Lean.Name.mkSimple ".base")'
    mkdir -p anon/.base
    put anon/.base.lean 'prelude\n\n/-! Hidden recursive glob base. -/\n'
  fi
  printf 'import Lake\nopen Lake DSL\n\npackage watch\n\nrequire fixed from "fixed"\n\n@[default_target]\nlean_lib Scoped where\n  srcDir := "anon"\n  roots := #[]\n  globs := #[%s]\n' "$glob" > lakefile.lean
  mkdir fixed
  put fixed/lakefile.toml 'name = "fixed"\n\n[[lean_lib]]\nname = "Fixed"\n'
  put fixed/Fixed.lean 'prelude\n\n/-! A library outside the scoped rescan. -/\n'
  # An anonymous glob also claims Init, so these modules have no implicit import
  put "$root/Old.lean" 'prelude\n\n/-! A kept hidden module of the scoped-glob fixture. -/\n'
  warm -- Scoped fixed/Fixed
  put "$root/New.lean" 'prelude\n\n/-! A new hidden module of the scoped-glob fixture. -/\n'
  file=$TREE/$root
  if [ "$1" = anonymous ]; then GLOB_DIR=$TREE/anon; else GLOB_DIR=$file; fi
  against_fresh --first "scoped_glob_named $prefix.New built" -- Scoped fixed/Fixed
  put "$file/Old.lean" 'prelude\n\n/-! An edited hidden module of the scoped-glob fixture. -/\n'
  against_fresh --first "scoped_glob_named $prefix.Old dirty" -- Scoped fixed/Fixed
  wnamed "$file/Old.lean" stat
  rm "$file/New.lean"
  against_fresh --first scoped_glob_named -- Scoped fixed/Fixed
}
scoped_glob_named() {
  wunit Scoped:modules named
  wnamed "$GLOB_DIR" stat
  if [ $# -gt 0 ]; then wmod "$1" "$2"; fi
  wreused Fixed
  resident_on || return 0
  wexp "scoped glob rescan log" \
    "$(tail -c +$((WB_FROM + 1)) "$LAKE_RESIDENT_WATCH_LOG" | jq -rs --arg d "$GLOB_DIR" \
      'any(.[]; .kind == "globFallback" and .library == "Scoped" and .dir == $d)')" true
  if [ "${CHECK_GLOB_FIXTURE:-0}" = 1 ]; then
    test_cmd "$LAKE" env lean --run "$RESIDENT_TEST_DIR/Place.lean" --glob-log "$LAKE_RESIDENT_WATCH_LOG" \
      "$WB_FROM" Scoped "$GLOB_DIR" || wfail "Place.lean rejected the scoped-glob naming fixture"
  fi
}

# Only an unowned build path falls through to source placement. Existing module outputs retain their owner, and an
# unrelated build side file remains `other`.
case_srcUnderBuild() {
  enter plain
  printf '\n[[lean_lib]]\nname = "G"\nsrcDir = ".lake/build/gen"\nglobs = ["G.*"]\n' >> lakefile.toml
  mkdir -p .lake/build/gen/G
  put .lake/build/gen/G.lean 'def g : Nat := 1\n'
  put .lake/build/gen/G/One.lean 'def gOne : Nat := 1\n'
  warm -- G
  put .lake/build/unrelated.rsp 'an unowned build side file\n'
  place_expect "$TREE/.lake/build/unrelated.rsp" "none other"
  place_expect "$(olean G.One)" "module G.One"
  put .lake/build/gen/G/New.lean 'def gNew : Nat := 1\n'
  against_fresh --first "named_new G:modules G.New $TREE/.lake/build/gen/G/New.lean" -- G
}

# The placement's exact side-file paths must not exempt an ordinary source or directory with a similar basename.
# Moving the directory away gives no child-create event: the directory event itself must name the module set and
# affected unit.
case_sideNameModule() {
  enter plain
  put W/usage-digests.lean 'def usageDigests : Nat := 1\n'
  mkdir -p W/D.stamps "$CASE_DIR/outside"
  put W/D.stamps/M.lean 'def stampsM : Nat := 1\n'
  warm --
  put W/usage-digests.lean 'def usageDigests : Nat := 2\n'
  mv W/D.stamps "$CASE_DIR/outside/D.stamps"
  against_fresh --first named_side_module --
}
named_side_module() {
  named_output 'W.«usage-digests»' "$TREE/W/usage-digests.lean"
  wunit W:modules named
  wnamed "$TREE/W/D.stamps" watch
  resident_on || return 0
  wexp "directory event names the removed module's unit" \
    "$(tail -c +$((WB_FROM + 1)) "$LAKE_RESIDENT_WATCH_LOG" | jq -rs \
      'any(.[] | select(.kind == "classes") | .units[]?; (.key | endswith("+W.«D.stamps».M")) and (.classes | index("named") != null))')" true
}

# More named paths than LAKE_RESIDENT_WATCH_MAX_NAMED: `watch: overflow`, every module checked.
case_overflowCap() {
  export LAKE_RESIDENT_WATCH_MAX_NAMED=2
  enter plain
  warm --
  put W/A.lean 'def a : Nat := 2\n'
  put W/C.lean 'def c : Nat := 4\n'
  put Warn.lean 'theorem warned : True := sorry\n-- edited\n'
  against_fresh --
  lw overflow 0
}

# An edit made while the kernel's queue overflows, whose event is lost: the drain held with
# LAKE_RESIDENT_WATCH_DRAIN_HOLD past max_queued_events, then an edit; `watch: overflow`, every module checked. Then, in
# a process of its own, the queue filled while the watch's walk is held right after it watched W, and an edit: once the
# walk goes on, it reads `IN_Q_OVERFLOW` before its publish and starts again from its beginning (two `walkStart` lines
# before its `published` line), and the build after the watch is `on` checks the edited module as a fresh Lake does.
case_overflowKernel() {
  local limit i
  if resident_on && [ ! -e /proc/sys/fs/inotify/max_queued_events ]; then
    echo "SKIP: residentWatch overflowKernel: /proc/sys/fs/inotify/max_queued_events does not exist (gVisor)"
    return 0
  fi
  enter plain
  export LAKE_RESIDENT_WATCH_DRAIN_HOLD=$CASE_DIR/hold
  warm --
  settle
  touch "$CASE_DIR/hold"
  limit=$(cat /proc/sys/fs/inotify/max_queued_events 2>/dev/null || echo 16384)
  echo "max_queued_events: $limit"
  # Each new file gives distinct events (IN_CREATE, IN_CLOSE_WRITE), which the kernel does not coalesce
  for i in $(seq $((limit / 2 + 100))); do : > ".lake/build/overflow-$i"; done
  rm -f .lake/build/overflow-*
  put W/A.lean 'def a : Nat := 2\n'
  rm "$CASE_DIR/hold"
  against_fresh --
  lw overflow 0
  restart_process
  unset LAKE_RESIDENT_WATCH_DRAIN_HOLD
  CASE_SUB=walk enter plain
  export LAKE_RESIDENT_WATCH_HOLD_WALK=$CASE_DIR/walk.go:W
  local_build --
  wb0 --
  lw first 0
  watch_phase setup checking on
  # W is watched in the hold; its files are no module's
  for i in $(seq $((limit / 2 + 100))); do : > "W/overflow-$i"; done
  rm -f W/overflow-*
  put W/A.lean 'def a : Nat := 2\n'
  touch "$CASE_DIR/walk.go"
  wait_watch_on
  if resident_on; then
    wexp "walkStart lines before the walk's published line" "$(tail -c +$((WB_FROM + 1)) "$LAKE_RESIDENT_WATCH_LOG" |
      jq -r -s '(map(.kind == "setup" and .step == "published") | index(true)) as $p
        | [.[:($p // length)][] | select(.kind == "setup" and .step == "walkStart")] | length')" 2
  fi
  against_fresh --
  lw on - -
  wmod W.A dirty
}

# A directory made while the kernel's queue overflows, whose events are lost: the drain held with
# LAKE_RESIDENT_WATCH_DRAIN_HOLD past max_queued_events, then W/Sub with the module W.Sub.M. The next build is a
# fallback (`watch: overflow`) that builds W.Sub.M, and the walk after it sets the watch up again, so that it watches
# W/Sub. That build's own writes name W's `modules` key at the build after it; after that build, a new source
# W/Sub/N.lean names W's `modules` key only through the watch of W/Sub, and the next build builds W.Sub.N as a fresh
# Lake does.
case_overflowNewDir() {
  local limit i
  if resident_on && [ ! -e /proc/sys/fs/inotify/max_queued_events ]; then
    echo "SKIP: residentWatch overflowNewDir: /proc/sys/fs/inotify/max_queued_events does not exist (gVisor)"
    return 0
  fi
  enter plain
  export LAKE_RESIDENT_WATCH_DRAIN_HOLD=$CASE_DIR/hold
  warm --
  settle
  touch "$CASE_DIR/hold"
  limit=$(cat /proc/sys/fs/inotify/max_queued_events 2>/dev/null || echo 16384)
  echo "max_queued_events: $limit"
  for i in $(seq $((limit / 2 + 100))); do : > ".lake/build/overflow-$i"; done
  rm -f .lake/build/overflow-*
  mkdir W/Sub
  put W/Sub/M.lean 'def subM : Nat := 1\n'
  rm "$CASE_DIR/hold"
  against_fresh --
  lw overflow 0
  wait_watch_on
  source_watch "$TREE/W/Sub" 1
  wb0 --
  lw on - -
  put W/Sub/N.lean 'def subN : Nat := 1\n'
  against_fresh --first "named_new W:modules W.Sub.N $TREE/W/Sub/N.lean" --
}

# A watched directory removed and made again while the drain is held: the build directory, a covered root, whose watch
# ends; `watch: gap`, every module checked.
case_gap() {
  enter plain
  export LAKE_RESIDENT_WATCH_DRAIN_HOLD=$CASE_DIR/hold
  warm --
  settle
  touch "$CASE_DIR/hold"
  cp -a .lake/build "$CASE_DIR/build.saved"
  rm -rf .lake/build
  cp -a "$CASE_DIR/build.saved" .lake/build
  rm "$CASE_DIR/hold"
  against_fresh --
  lw gap 0
}

# A covered root removed: `watch: gap`, every module checked, as a fresh Lake builds them. That build makes the root
# again, and the watch's walk adds its watches after the build's `exit` frame; once the watch is `on` again, an `.olean`
# removed in that root names its module, which the next build restores as a fresh Lake does.
case_rootGone() {
  enter plain
  warm --
  rm -rf .lake/build
  against_fresh --
  lw gap 0
  walk_after_exit
  wait_watch_on
  rm "$(olean W.A)"
  against_fresh --
  lw on - -
  wmod W.A dirty named
}

# A build directory removed and made again by another build, after the watch is `on`: at the next build's start the
# root has no live watch, so the build is a fallback (`gap`), and the watch's walk adds the root's watches after that
# build's `exit` frame; once the watch is `on` again, an `.olean` removed in that root names its module, which the next
# build restores as a fresh Lake does.
case_rootRemade() {
  enter plain
  warm --
  rm -rf .lake/build
  local_build --
  against_fresh --
  lw gap 0
  walk_after_exit
  wait_watch_on
  rm "$(olean W.A)"
  against_fresh --
  lw on - -
  wmod W.A dirty named
}

# A root's `.lake/build` that the first build made: the watch's walk, after that build, watches it, so the build after
# the watch is `on` is no `gap`; it checks every module, since the first build compiled them and kept none. Then
# it is removed and made again by a build with the process off: the next build is a `gap`, its walk after its `exit`
# frame, and once the watch is `on` again an `.olean` removed there names its module.
case_buildDirLater() {
  enter plain
  wb0 --
  lw first 0
  wait_watch_on
  against_fresh --
  lw on 0 5
  rm -rf .lake/build
  local_build --
  against_fresh --
  lw gap 0
  walk_after_exit
  wait_watch_on
  rm "$(olean W.A)"
  against_fresh --
  lw on - -
  wmod W.A dirty named
}

# The cache's `outputs/<scope>/` that the first build made (the tree built before with the cache off): the watch's walk,
# after that build, watches it, so the build after the watch is `on` is no `gap`. Then it is removed and made again by
# a build with the process off (which builds an edited W.C): the next build is a `gap`, its walk after its `exit` frame,
# and once the watch is `on` again the removal of the mappings there names W.C.
case_cacheDirLater() {
  enter plain
  local_build --
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  put W/C.lean 'def c : Nat := 4\n'
  wb0 --
  lw first 0
  test_exp -d "$LAKE_CACHE_DIR/outputs"
  wait_watch_on
  against_fresh --
  lw on - -
  rm -rf "$LAKE_CACHE_DIR/outputs"/*
  put W/C.lean 'def c : Nat := 5\n'
  local_build --
  test_exp -n "$(find "$LAKE_CACHE_DIR/outputs" -mindepth 1 -maxdepth 1 -type d)"
  against_fresh --
  lw gap 0
  walk_after_exit
  wait_watch_on
  find "$LAKE_CACHE_DIR/outputs" -type f -name '*.json' -delete
  against_fresh --
  lw on - -
  wmod W.C dirty named
}

# A load input that does not end the process (`-R`): `watch: reload`, every module checked; the watch's walk runs again
# after that build's `exit` frame.
case_reload() {
  enter plain
  warm --
  against_fresh -- -R
  lw reload 0
  walk_after_exit
}

# A build whose store is empty at its start, the first of a new process and a fallback after kept results (`-R`,
# `watch: reload`), runs with no store hook: its watch log object gives `storeAtStart: 0` and `storeHook: false`, and
# its line and object give every module `checked`. A build with kept results runs with the hook and reuses every
# module.
case_emptyStartStore() {
  enter plain
  local_build --
  wb0 --
  lw first 0 5 0
  store_hook "the first build" empty
  wait_watch_on
  against_fresh --
  lw on 5 0 0
  store_hook "the build with kept results" kept
  against_fresh -- -R
  lw reload 0 5 0
  store_hook "the -R build" empty
}
# store_hook WHAT START: the last build's watch log object gives, where START is `empty`, `storeAtStart` 0, `storeHook`
# false and each of the five modules `checked`, with `keysRun` 0 and no reason; where START is `kept`, `storeAtStart`
# above 0 and `storeHook` true
store_hook() {
  resident_on || return 0
  wobj
  echo "$1: storeAtStart $(wq '.storeAtStart'), storeHook $(wq '.storeHook')"
  if [ "$2" = empty ]; then
    wexp "$1: storeAtStart" "$(wq '.storeAtStart')" 0
    wexp "$1: storeHook" "$(wq '.storeHook')" false
    wexp "$1: modules" "$(wq '[.modules[]? | "\(.module) \(.outcome) \(.keysRun) \(.reason)"] | join(", ")')" \
      "W checked 0 null, W.A checked 0 null, W.B checked 0 null, W.C checked 0 null, Warn checked 0 null"
  else
    wexp "$1: storeAtStart above 0" "$(wq '.storeAtStart > 0')" true
    wexp "$1: storeHook" "$(wq '.storeHook')" true
  fi
}

# A library's source root `sources/current/tree`, with `current` a link to A, retargeted to B while A remains: the
# root's real path differs, `watch: reload`; the watches move to B, so an edit in B is checked and one in A names
# nothing.
case_ancestorRetarget() {
  enter plain
  rm -rf W W.lean Warn.lean
  printf 'name = "watch"\ndefaultTargets = ["R"]\nsrcDir = "sources/current/tree"\n\n[[lean_lib]]\nname = "R"\nglobs = ["R.*"]\n' \
    > lakefile.toml
  mkdir -p sources/A/tree/R
  put sources/A/tree/R.lean 'import R.S\n\ndef r : Nat := s + 1\n'
  put sources/A/tree/R/S.lean 'def s : Nat := 1\n'
  cp -a sources/A sources/B
  ln -s A sources/current
  warm --
  ln -sfn B sources/current
  against_fresh --
  lw reload 0
  wait_watch_on
  put sources/B/tree/R/S.lean 'def s : Nat := 2\n'
  against_fresh --
  wmod R.S dirty named
  wb0 --
  put sources/A/tree/R/S.lean 'def s : Nat := 3\n'
  against_fresh --
  lw on 2 0
}

# ============================================================================================================
# The walk and the background check, off every build's path (plain; targets in keepStopped's queued step)
# ============================================================================================================

# walk_after_exit: the watch's walk runs after the last build: the build's object gives `exitAt`, and the walk's next
# `walkStart` line after that object in the watch log (waited for up to 10 s) an `at` not before it
walk_after_exit() {
  resident_on || return 0
  wobj
  local exit_at walk_at=none
  exit_at=$(wq '.exitAt // "none"')
  for _ in $(seq 100); do
    walk_at=$(tail -c +$((WB_FROM + 1)) "$LAKE_RESIDENT_WATCH_LOG" | jq -r -s '
      (map(.kind == "build" and (.stopped | not)) | index(true)) as $b
      | if $b == null then "none"
        else [.[($b + 1):][] | select(.kind == "setup" and .step == "walkStart")] | .[0].at // "none" end' \
      2>/dev/null) ||
      walk_at=none
    [ "$walk_at" = none ] || break
    sleep 0.1
  done
  if ! [[ $exit_at =~ ^[0-9]+$ && $walk_at =~ ^[0-9]+$ ]]; then
    wfail "client $RB_PID: want its object's exitAt and a walkStart line after it," \
      "got exitAt $exit_at, walkStart $walk_at"
  elif [ "$walk_at" -lt "$exit_at" ]; then
    wfail "client $RB_PID: its walk started at $walk_at, before its exit frame at $exit_at"
  fi
}
# wstopped WANT: the last build's line gives `keepStopped` WANT
wstopped() { wexp "client $RB_PID: keepStopped" "$(rfield "$RB_PID" keepStopped)" "$1"; }
# watch_fields: the last build's line's watch fields, `watch` and its four counts, as one JSON object
watch_fields() {
  rline "$RB_PID" | jq -c '{watch, reusedModules, checkedModules, targetModules, refetchedKeys}' 2>/dev/null
}
# start_classes: the `classes` line of the last build's start, each unit with its classes sorted and the units sorted by
# key; `none` where there is none
start_classes() {
  tail -c +$((WB_FROM + 1)) "$LAKE_RESIDENT_WATCH_LOG" 2>/dev/null | jq -c -s '
    map(select(.kind == "classes")) | .[0] | if . == null then "none"
    else [.units[]? | {key, classes: (.classes | sort)}] | sort_by(.key) end' 2>/dev/null || echo none
}
# check_dropped SUFFIX...: the background check's last `end` line gives, among the units that it dropped, one whose key
# ends with each SUFFIX
check_dropped() {
  resident_on || return 0
  local units s
  units=$(jq -c -s 'map(select(.kind == "check" and .step == "end")) | last // {} | .droppedUnits // []' \
    "$LAKE_RESIDENT_WATCH_LOG" 2>/dev/null) || units='[]'
  for s in "$@"; do
    wexp "the check's end line: a dropped unit *$s" "$(jq -r --arg s "$s" 'any(.[]; endswith($s))' <<<"$units")" true
  done
}
# check_kept SUFFIX...: the background check's last `end` line drops no unit whose key ends with SUFFIX
check_kept() {
  resident_on || return 0
  local units s
  units=$(jq -c -s 'map(select(.kind == "check" and .step == "end")) | last // {} | .droppedUnits // []' \
    "$LAKE_RESIDENT_WATCH_LOG" 2>/dev/null) || units='[]'
  for s in "$@"; do
    wexp "the check's end line: a dropped unit *$s" "$(jq -r --arg s "$s" 'any(.[]; endswith($s))' <<<"$units")" false
  done
}
# check_restarted: the background check stopped for the last build and started again, reading that build's keep: after
# the check's first `stopped` line, its next `start` line (waited for up to 10 s) gives the `invocation` of the last
# build's object
check_restarted() {
  resident_on || return 0
  wobj
  local inv got=none
  inv=$(wq '.invocation // "none"')
  if [ "$inv" = none ]; then wfail "client $RB_PID: its object gives no invocation"; return 0; fi
  for _ in $(seq 100); do
    got=$(jq -r -s '
      (map(.kind == "check" and .step == "stopped") | index(true)) as $s
      | if $s == null then "no stopped line"
        else [.[($s + 1):][] | select(.kind == "check" and .step == "start")]
          | .[0].invocation // "no start line after it"
        end' "$LAKE_RESIDENT_WATCH_LOG" 2>/dev/null) || got=none
    [ "$got" != "$inv" ] || break
    sleep 0.1
  done
  wexp "the check's start line after its stopped line: the invocation of client $RB_PID's keep" "$got" "$inv"
}

# The first build of a new process runs with no watch set (its object gives no walk's watches) and checks every module
# as a fresh Lake does; after its `exit` frame and its keep, the walk adds the watches and publishes them, and then the
# background check runs: the status reads `setup` while the walk is held, `checking` while the check is held, then
# `on`.
case_firstOffPath() {
  enter plain
  export LAKE_RESIDENT_WATCH_HOLD_WALK=$CASE_DIR/walk.go LAKE_RESIDENT_WATCH_HOLD_CHECK=$CASE_DIR/check.go
  local_build --
  against_fresh --
  lw first 0
  if resident_on; then wexp "client $RB_PID: its object gives watches" "$(wq 'has("watches")')" false; fi
  watch_phase setup checking on
  walk_after_exit
  touch "$CASE_DIR/walk.go"
  watch_phase checking on
  wpub
  if resident_on; then
    [[ $(jq -r '.watchCount // 0' <<<"$WPUB") =~ ^[1-9][0-9]*$ ]] ||
      wfail "the walk's published line gives no watch: $WPUB"
  fi
  touch "$CASE_DIR/check.go"
  wait_watch_on
}

# A build while the walk is held after it watched W runs at once with Lake's stamps (`watch: setup`), as a fresh Lake's
# build; the walk parks for it (`walkParked`, before the build's object) and goes on after its keep (`walkResumed`,
# after that object), and once the watch is `on` the next build reuses every module.
case_buildDuringWalk() {
  enter plain
  export LAKE_RESIDENT_WATCH_HOLD_WALK=$CASE_DIR/walk.go:W
  local_build --
  wb0 --
  lw first 0
  watch_phase setup checking on
  against_fresh --
  lw setup 0
  touch "$CASE_DIR/walk.go"
  wait_watch_on
  if resident_on; then
    wexp "the walk's walkParked line, the build's object, then the walk's walkResumed line" \
      "$(tail -c +$((WB_FROM + 1)) "$LAKE_RESIDENT_WATCH_LOG" | jq -r -s '
        def at(f): map(f) | index(true);
        [at(.kind == "setup" and .step == "walkParked"), at(.kind == "build" and (.stopped | not)),
          at(.kind == "setup" and .step == "walkResumed")]
        | if any(.[]; . == null) then "missing: \(.)" elif .[0] < .[1] and .[1] < .[2] then "ordered"
          else "out of order: \(.)" end')" ordered
  fi
  wb0 --
  lw on 5 0 0
}

# With the walk held after it watched W, a status request answers within 1 s with `watch=setup`, and in 2 s of the
# timer no drain reads the inotify descriptor: an edit of W.C in the hold reaches the walk once it goes on, which names
# W.C for the next build, and its published line gives no dropped event.
case_walkLockFree() {
  local t0 t1 v
  enter plain
  export LAKE_RESIDENT_WATCH_HOLD_WALK=$CASE_DIR/walk.go:W
  local_build --
  wb0 --
  lw first 0
  watch_phase setup checking on
  put W/C.lean 'def c : Nat := 4\n'
  if resident_on; then
    t0=$(now_ms)
    v=$(watch_value)
    t1=$(now_ms)
    wexp "status's watch with the walk held" "$v" setup
    [ $((t1 - t0)) -le 1000 ] || wfail "status answered in $((t1 - t0)) ms with the walk held, want at most 1000 ms"
  fi
  sleep 2
  touch "$CASE_DIR/walk.go"
  wait_watch_on
  wpub
  wexp "the walk's droppedEvents" "$(jq -r '.droppedEvents // "none"' <<<"$WPUB")" 0
  against_fresh --first "wmod W.C dirty named" --
}

# The walk stopped while it reads the events of the watches that a setup retired: a reload's walk (`-R`) removes
# the old watches and reads the events queued on them, a backlog of several 64 KiB reads made while the drain was held,
# and LAKE_RESIDENT_WATCH_HOLD_RETIRED holds it after its first read. Two builds then each stop a walk there, so that it
# parks before its next read (its `walkParked` line gives its first read's `droppedEvents`) and the build waits less
# than 1 s for the stop: the first build after `-R` loads again (`watch: reload`), so a new walk takes over the rest of
# the backlog and holds after its own first read; the second reuses that load (`watch: setup`), so the parked walk goes
# on after it. That walk reads the rest before its publish: its `published` line gives the `droppedEvents` of the same
# steps in a process of their own where no build stops the walk.
case_retiredDrain() {
  local limit control
  if resident_on && [ ! -e /proc/sys/fs/inotify/max_queued_events ]; then
    echo "SKIP: residentWatch retiredDrain: /proc/sys/fs/inotify/max_queued_events does not exist (gVisor)"
    return 0
  fi
  limit=$(cat /proc/sys/fs/inotify/max_queued_events 2>/dev/null || echo 16384)
  RETIRED_FILES=$(( (limit - 2000) / 3 < 3000 ? (limit - 2000) / 3 : 3000 ))
  retired_drain control
  control=$RETIRED_DROPPED
  restart_process
  retired_drain stop
  resident_on || return 0
  wexp "the published droppedEvents after the stops in the retired drain, against the walk with no stop" \
    "$RETIRED_DROPPED" "$control"
}
# retired_drain control|stop: `retiredDrain`'s steps in a process of their own, `stop` with its two builds in the holds;
# RETIRED_DROPPED is the published droppedEvents of the walk that ends the reload's setup
retired_drain() {
  local i held
  CASE_SUB=$1 enter plain
  export LAKE_RESIDENT_WATCH_DRAIN_HOLD=$CASE_DIR/hold LAKE_RESIDENT_WATCH_HOLD_RETIRED=$CASE_DIR/retired.go
  # The hold exists before the process starts: a drain checks it once, before its reads, so a hold made later leaves a
  # drain already past that check free to read the backlog
  touch "$CASE_DIR/hold"
  # The first build reads the sources more than 2 s after their copy, so that it records their stamps
  # (`maySourceStamp`) and no later build writes `.lake/build/source.stamps`: the reload's write there lands under the
  # retired watches, 4 events where it records nothing and 7 where it records the stamps, as a reload 2 s after the copy
  # does
  sleep 2.5
  warm --
  settle
  # Distinct new files give distinct events (IN_CREATE, IN_CLOSE_WRITE, then IN_DELETE), which the kernel does not
  # coalesce; each takes 32 bytes, so 3,000 files give about four 64 KiB reads
  for i in $(seq "$RETIRED_FILES"); do : > ".lake/build/retired-$i"; done
  rm -f .lake/build/retired-*
  wb0 -- -R
  lw reload 0
  RETIRED_FROM=$WB_FROM RETIRED_DROPPED=none
  if resident_on; then
    poll 60 retired_seen retiredHeld 0 || wfail "no retiredHeld line of the reload's walk within 60 s"
    held=$(retired_step retiredHeld 0)
    if [ "$1" = stop ]; then
      retired_stop 0 reload
      retired_stop 1 setup
    fi
  fi
  touch "$CASE_DIR/retired.go"
  rm "$CASE_DIR/hold"
  wait_watch_on
  resident_on || return 0
  RETIRED_DROPPED=$(retired_step published 0)
  wexp "the published droppedEvents, at least the backlog's $((3 * RETIRED_FILES)) events" "$(jq -n \
    --argjson d "${RETIRED_DROPPED/none/null}" --argjson n "$((3 * RETIRED_FILES))" '$d != null and $d >= $n')" true
  wexp "the first retiredHeld line's droppedEvents, below the published count (a backlog of several reads)" "$(jq -n \
    --argjson h "${held/none/null}" --argjson d "${RETIRED_DROPPED/none/null}" \
    '$h != null and $d != null and $h < $d')" true
}
# retired_stop I WATCH: once the walk writes its retiredHeld line I (from 0, after RETIRED_FROM), a build here stops it:
# the build's line gives WATCH, it waits less than 1 s for the stop, and walkParked line I gives that retiredHeld line's
# droppedEvents (no read after the stop)
retired_stop() {
  local held parked
  poll 60 retired_seen retiredHeld "$1" || wfail "no retiredHeld line $1 of a walk within 60 s"
  held=$(retired_step retiredHeld "$1")
  against_fresh --
  lw "$2" 0
  wobj
  wexp "client $RB_PID: stopWaitMs below 1000" "$(wq '.stopWaitMs < 1000')" true
  parked=$(retired_step walkParked "$1")
  wexp "client $RB_PID: walkParked line $1's droppedEvents, against retiredHeld line $1's" "$parked" "$held"
}
# retired_step STEP I: the droppedEvents of the walk's setup line I (from 0) with step STEP after RETIRED_FROM, else
# `none`
retired_step() {
  local v
  v=$(tail -c +$((RETIRED_FROM + 1)) "$LAKE_RESIDENT_WATCH_LOG" 2>/dev/null | jq -r -s --arg s "$1" --argjson i "$2" \
    'map(select(.kind == "setup" and .step == $s)) | .[$i].droppedEvents // "none"' 2>/dev/null) || true
  echo "${v:-none}"
}
retired_seen() { [ "$(retired_step "$1" "$2")" != none ]; }

# The window between the first build's keep and its walk's first watch: with the walk held before its first watch, after
# the first build's read and keep, another process removes W.C's `.olean`, rewrites W.A's trace in place, edits W.D's
# source, makes a new module W.Q under W's glob, and, the artifact cache on and the service off, rewrites W.E's
# `.olean.hash`, none of which any event shows. The background check finds W.C's and W.A's files changed, `W:modules`'
# result different and W.E's `.olean.hash` changed against the identity that the keep recorded, and keeps none of their
# units, as its `end` line gives; the next build checks W.C, W.A, W.D and W.E (W.E `checked`), builds W.Q, reuses Warn,
# and gives a fresh Lake's modules, verdicts and outputs.
case_gapWindow() {
  local trace hash
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  enter plain
  put W/D.lean 'def d : Nat := 1\n'
  put W/E.lean 'def e : Nat := 1\n'
  export LAKE_RESIDENT_WATCH_HOLD_WALK=$CASE_DIR/walk.go
  local_build --
  wb0 --
  lw first 0
  watch_phase setup checking on
  trace=$(olean W.A)
  trace=${trace%.olean}.trace
  hash=$(olean W.E).hash
  test_exp -f "$trace"
  test_exp -f "$hash"
  rm "$(olean W.C)"
  rewrite_in_place "$trace"
  put W/D.lean 'def d : Nat := 2\n'
  put W/Q.lean 'def q : Nat := 1\n'
  chmod u+w "$hash"
  printf '0000000000000000' > "$hash"
  touch "$CASE_DIR/walk.go"
  wait_watch_on
  check_dropped +W.C +W.A +W.E W:modules
  against_fresh --first gap_window_checked --
}
gap_window_checked() {
  lw on - -
  wmod W.C dirty
  wmod W.A dirty
  wmod W.D dirty
  wmod W.E checked
  wmod W.Q built
  wreused Warn
}

# gapWindow's new module alone: in the same window another process only makes W.Q under W's glob, so no module below
# `W:modules` changes and no later event names one. Only the check's comparison of `W:modules`' result can drop it;
# a check that keeps the old list leaves W.Q out of the next build, unlike a fresh Lake.
case_gapWindowQ() {
  enter plain
  export LAKE_RESIDENT_WATCH_HOLD_WALK=$CASE_DIR/walk.go
  local_build --
  wb0 --
  lw first 0
  watch_phase setup checking on
  put W/Q.lean 'def q : Nat := 1\n'
  echo "gapWindowQ: W/Q.lean made at $(now_ms), the walk held"
  touch "$CASE_DIR/walk.go"
  wait_watch_on
  if resident_on; then
    echo "gapWindowQ: the watch log's setup and check lines since the first build:"
    tail -c +$((WB_FROM + 1)) "$LAKE_RESIDENT_WATCH_LOG" | jq -c 'select(.kind == "setup" or .kind == "check")'
  fi
  check_dropped W:modules
  against_fresh --first gap_window_q_built --
}
gap_window_q_built() {
  lw on - -
  wmod W.Q built
  wreused Warn
}

# With the walk held after it watched and listed W, another process makes W/New with the module W.New.A: the walk reads
# the hold's events before its publish, watches W/New (its `added` line before its `published` line) and names the
# module set and W.New.A; after the watch is `on`, an edit of W/New/A.lean names W.New.A, and the next build builds it
# as a fresh Lake does.
case_walkEvents() {
  enter plain
  export LAKE_RESIDENT_WATCH_HOLD_WALK=$CASE_DIR/walk.go:W
  local_build --
  wb0 --
  lw first 0
  watch_phase setup checking on
  mkdir W/New
  put W/New/A.lean 'def newA : Nat := 1\n'
  touch "$CASE_DIR/walk.go"
  wait_watch_on
  if resident_on; then
    wexp "the walk's added line of W/New, before its published line" \
      "$(tail -c +$((WB_FROM + 1)) "$LAKE_RESIDENT_WATCH_LOG" | jq -r -s --arg d "$TREE/W/New" '
        (map(.kind == "setup" and .step == "added" and .path == $d) | index(true)) as $a
        | (map(.kind == "setup" and .step == "published") | index(true)) as $p
        | if $a == null or $p == null then "missing" elif $a < $p then "before" else "after" end')" before
  fi
  wpub
  wexp "W/New among the walk's source watches" \
    "$(jq -r --arg d "$TREE/W/New" '[.watches[]? | select(.source and .path == $d)] | length' <<<"$WPUB")" 1
  put W/New/A.lean 'def newA : Nat := 2\n'
  against_fresh --first walk_events_named --
}
walk_events_named() {
  wunit W:modules named
  wmod W.New.A built
  wnamed "$TREE/W/New/A.lean" watch
}

# With the background check held, the status reads `checking`, and a build after an edit of
# W.C runs at once with Lake's stamps (`watch: checking`), as a fresh Lake's build; the check stops for it and starts
# again after its keep, reading that keep, and once the check ends the next build reuses what that keep kept.
case_checkHeld() {
  enter plain
  export LAKE_RESIDENT_WATCH_HOLD_CHECK=$CASE_DIR/check.go
  local_build --
  wb0 --
  lw first 0
  watch_phase checking on
  put W/C.lean 'def c : Nat := 4\n'
  against_fresh --first "lw checking 0" --
  check_restarted
  touch "$CASE_DIR/check.go"
  wait_watch_on
  against_fresh --
  lw on - -
  wreused W.A W.B Warn
}

watch_idle_guard() (
  cd "$WORK"
  exec "$LAKE" env lean --run "$RESIDENT_TEST_DIR/../residentLife/Guard.lean" "$@"
)
watch_idle_observer_ready() {
  proc_alive "$IDLE_OBSERVER_PID" "$IDLE_OBSERVER_START" && [ -e "$CASE_DIR/observe.go.ready" ]
}
idle_check_new() {
  local pid start
  test_exp "$(rfield "$RB_PID" newProcess)" = true
  pid=$(builder_of "$RB_PID")
  start=$(proc_start_time "$pid")
  test_exp "$pid:$start" != "$1:$2"
  test_cmd proc_alive "$pid" "$start"
  cp "$(resident_record "$pid")" "$CASE_DIR/next.record"
}
idle_check_running() {
  proc_alive "$1" "$2" && [ "$(watch_value)" = checking ]
}
case_idleDuringCheck() {
  local client client_start pid start record gate out origin rc=0
  enter targets
  # `nostop:` keeps the check held through the exit's stop request: an exit that joined the check misses the bound
  export LAKE_RESIDENT_IDLE=3 LAKE_RESIDENT_WATCH_HOLD_CHECK=nostop:$CASE_DIR/check.go \
    LAKE_RESIDENT_IDLE_LOG=$CASE_DIR/idle-decisions.jsonl
  if ! resident_on; then
    against_fresh --
    return
  fi
  LAKE=$(realpath "$(command -v "$LAKE")")
  local_build --
  WB_FROM=$(fsize "$LAKE_RESIDENT_WATCH_LOG")
  WOBJ_FOR=
  start_build -- hold
  client=$RB_PID
  client_start=$(proc_start_time "$client")
  test_cmd poll 120 test -f "$CASE_DIR/held.started"
  pid=$(jq -sr --argjson client "$client" \
    '[.[] | select(.phase == "start" and .clientPid == $client)] | last | .builderPid' "$RLOG")
  [[ $pid =~ ^[0-9]+$ ]] || fail "$CASE: no resident start line for held client $client"
  start=$(proc_start_time "$pid")
  BUILDER=$pid
  record=$(resident_record "$pid")
  gate=$CASE_DIR/observe.go
  out=$CASE_DIR/idle.observations
  (
    cd "$WORK"
    exec timeout 90 "$LAKE" env lean --run "$RESIDENT_TEST_DIR/../residentLife/Guard.lean" \
      --observe "$pid" "$start" "$record" "$gate" "$LAKE_RESIDENT_IDLE_LOG" "$client" "$client_start" 3000 4000
  ) > "$out" 2>&1 &
  IDLE_OBSERVER_PID=$!
  IDLE_OBSERVER_START=$(proc_start_time "$IDLE_OBSERVER_PID")
  poll 60 watch_idle_observer_ready || { cat "$out"; fail "$CASE: the idle observer did not become ready"; }
  touch "$gate"
  test_cmd poll 5 test -s "$gate.started"
  touch "$CASE_DIR/go"
  collect "$client"
  cat "$RB_OUT"
  want_exit 0
  expect_resident "$client"
  test_exp "$(builder_of "$client")" = "$pid"
  (
    sleeper=
    trap 'if [ -n "$sleeper" ]; then kill "$sleeper" 2>/dev/null; fi; exit' TERM INT
    sleep 20 & sleeper=$!
    wait "$sleeper" || exit
    touch "$CASE_DIR/check.go"
  ) &
  IDLE_RELEASE_PID=$!
  IDLE_RELEASE_START=$(proc_start_time "$IDLE_RELEASE_PID")
  if [ "$(rfield "$client" watch)" = unavailable ]; then
    echo "SKIP: residentWatch $CASE: the watch is unavailable"
    return
  fi
  WB_FIRST=0
  wtable
  test_cmd poll 2 idle_check_running "$pid" "$start"
  poll 2 test -s "$gate.origin" || { cat "$out"; fail "$CASE: the build did not publish its origin"; }
  origin=$(cat "$gate.origin")
  test_exp ! -e "$CASE_DIR/check.go"
  wait "$IDLE_OBSERVER_PID" || rc=$?
  IDLE_OBSERVER_PID=
  cat "$out"
  [ "$rc" = 0 ] || fail "$CASE: the idle observer exited $rc"
  watch_idle_guard --until "$origin" 4001 > "$CASE_DIR/check-held-through.ms"
  test_exp ! -e "$CASE_DIR/check.go"
  if [ -e "$record" ]; then
    echo "$CASE: record remains after the identified process exited: $record"
    cat "$record"
    fail "$CASE: the idle exit left its record"
  fi
  test_exp ! -e "${record%.json}.lock"
  test_exp ! -e "${record%.json}.exit"
  test_exp ! -e "$(resident_secret "$(jq -r '.id' "$gate.record")")"
  if proc_alive "$pid" "$start"; then fail "$CASE: the background check delayed idle exit"; fi
  test_cmd jq -e -s \
    'any(.[]; .kind == "check" and .step == "start") and
     all(.[]; .kind != "check" or (.step != "end" and .step != "stopped"))' \
    "$LAKE_RESIDENT_WATCH_LOG"
  touch "$CASE_DIR/check.go"
  put T/M.lean 'def m : Nat := 5\n'
  against_fresh --first "idle_check_new $pid $start" --
  want_exit 0
}

# The background task held after the walk's publish, before its `notify`, which writes the record under the
# process's status (LAKE_RESIDENT_WATCH_HOLD_NOTIFY, whose file the case never makes; the stop that the exit requests
# ends the hold): an exit that comes due there ends the process within 2 s, through `shutdown` (its record gone and
# no exit status file), and the next build starts a new process. One step for each order that reaches the exit check:
# `timer`, SIGTERM while the first build's task holds, which the timer's exit check reads; `afterBuild`, SIGTERM during
# a build that came while the watch was `checking`, whose end starts a task that publishes at once (no second walk) and
# holds, while the exit check of the build's connection (or the timer's, if it comes first) reads the signal.
case_exitAtNotify() {
  if [ -n "${RESIDENT_WATCH_STEP:-}" ]; then
    CASE=$CASE.$RESIDENT_WATCH_STEP
    "steps_exitAtNotify_$RESIDENT_WATCH_STEP"
    return
  fi
  subruns RESIDENT_WATCH_STEP step timer afterBuild
}
steps_exitAtNotify_timer() {
  enter plain
  export LAKE_RESIDENT_WATCH_HOLD_NOTIFY=$CASE_DIR/notify.go
  local_build --
  wb0 --
  lw first 0
  notify_held
  if resident_on; then
    term_target
    resident_signal TERM "$BUILDER" "$TERM_START"
    term_exit "$(now_ms)"
  fi
  wb0 --
  lw first 0
}
steps_exitAtNotify_afterBuild() {
  local held tries=0
  enter targets
  export LAKE_RESIDENT_WATCH_HOLD_NOTIFY=$CASE_DIR/notify.go
  local_build --
  wb0 --
  lw first 0
  notify_held
  term_target
  rm -f "$CASE_DIR/held.started" "$CASE_DIR/go"
  start_build -- hold
  held=$RB_PID
  wait_file "$CASE_DIR/held.started" 120 || { touch "$CASE_DIR/go"; collect "$held"; cat "$RB_OUT"; fail "$CASE: hold did not start"; }
  # The process defers SIGTERM for the build of a connected client
  if resident_on; then resident_signal TERM "$BUILDER" "$TERM_START"; fi
  touch "$CASE_DIR/go"
  collect "$held"
  cat "$RB_OUT"
  want_exit 0
  expect_resident "$RB_PID"
  lw checking 0
  if resident_on; then
    wexp "client $RB_PID: builder" "$(builder_of "$RB_PID")" "$BUILDER"
    # The bound runs from the build's `idle` record, which the process writes once it has freed what the build held
    while [ -e "$TERM_REC" ] && [ "$(jq -r '.state' "$TERM_REC" 2>/dev/null)" != idle ]; do
      tries=$((tries + 1))
      [ "$tries" -lt 2400 ] || fail "$CASE: the record $TERM_REC does not read idle within 120 s of client $RB_PID's end"
      sleep 0.05
    done
    term_exit "$(now_ms)"
    wexp "walkStart lines in the watch log (the first build's walk alone)" \
      "$(jq -s 'map(select(.kind == "setup" and .step == "walkStart")) | length' "$LAKE_RESIDENT_WATCH_LOG")" 1
  fi
  wb0 --
  lw first 0
}
# notify_held: the background task of the case's process holds after its walk's publish, before its notify: the status
# reads `checking`, answered within 1 s, the watch log has the walk's `published` line after the last build, and no
# check has started
notify_held() {
  resident_on || return 0
  local t0 t1 v
  watch_phase checking on
  poll 10 published_since || wfail "no published line of a walk after client $RB_PID's build"
  t0=$(now_ms)
  v=$(watch_value)
  t1=$(now_ms)
  wexp "status's watch with rule 10's task held before its notify" "$v" checking
  [ $((t1 - t0)) -le 1000 ] || wfail "status answered in $((t1 - t0)) ms with rule 10's task held, want at most 1000 ms"
  wexp "check lines with rule 10's task held before its notify" \
    "$(jq -s 'map(select(.kind == "check")) | length' "$LAKE_RESIDENT_WATCH_LOG")" 0
}
published_since() {
  tail -c +$((WB_FROM + 1)) "$LAKE_RESIDENT_WATCH_LOG" 2>/dev/null |
    jq -e -s 'any(.[]; .kind == "setup" and .step == "published")' > /dev/null 2>&1
}
# term_target: TERM_START, the start time of the case's process (BUILDER), and TERM_REC, its record
term_target() {
  resident_on || return 0
  TERM_START=$(proc_start_time "$BUILDER") || fail "$CASE: the process $BUILDER does not run"
  TERM_REC=$(resident_record "$BUILDER") || fail "$CASE: no record names the process $BUILDER"
}
# term_exit FROM: the case's process, sent SIGTERM, ends within 2 s of FROM (`now_ms`), through `shutdown`, which
# removes its record first, so that its start shell writes no exit status. Past the bound the case fails with what tells
# a held status from a slow exit: whether `lake resident status`, whose answer reads the status, answers within 10 s
term_exit() {
  local ms out rc
  while proc_alive "$BUILDER" "$TERM_START"; do
    ms=$(($(now_ms) - $1))
    if [ "$ms" -gt 2000 ]; then
      out=$(timeout 10 "$LAKE" resident status 2>&1) && rc=0 || rc=$?
      fail "$CASE: the process $BUILDER still runs $ms ms after its exit came due; lake resident status then:" \
        "exit $rc, output: $out; after it, the process $(proc_alive "$BUILDER" "$TERM_START" && echo runs ||
        echo has ended) and its record is $(test -e "$TERM_REC" && echo there || echo gone)"
    fi
    sleep 0.05
  done
  wexp "the record of the process $BUILDER after its exit" "$(test -e "$TERM_REC" && echo there || echo gone)" gone
  wexp "the exit status file of the process $BUILDER" "$(test -e "${TERM_REC%.json}.exit" && echo there || echo none)" \
    none
}

# The background check of a key whose function fails at a fetch after it fetched its native facets (`recBuildDynlib` of
# P.A, a module of the precompiled library P, fetches the `dynlib` of the extern library natc, which no keep keeps): the
# check drops P.A, and no file of the tree or of the Lake cache changes from before the check to 2 s after its end, so
# that no job that the check started writes once check-only mode has ended.
case_checkFailedFetch() {
  local before after
  enter natives
  export LAKE_RESIDENT_WATCH_HOLD_WALK=$CASE_DIR/walk.go
  local_build --
  wb0 --
  lw first 0
  watch_phase setup checking on
  before=$(files_state)
  touch "$CASE_DIR/walk.go"
  wait_watch_on
  resident_on || return 0
  check_dropped P.A
  sleep 2
  after=$(files_state)
  if [ "$before" != "$after" ]; then
    diff <(printf '%s\n' "$before") <(printf '%s\n' "$after") || true
    wfail "files of the tree or of the Lake cache changed from before the check to 2 s after its end"
  fi
}
# files_state: each file of the case's tree and Lake cache, with its size, modification time and inode
files_state() { { find "$TREE" "$LAKE_CACHE_DIR" -type f -printf '%p %s %T@ %i\n' 2>/dev/null || true; } | sort; }

# A build that comes while a keep runs, before the check has ended, stops that keep and waits for no keep: the keep,
# held at a point (LAKE_RESIDENT_WATCH_HOLD_KEEP), stops there and publishes nothing, and the build ends
# while the hold's file is still absent, with `keepStopped: true` and `watch: setup`, its object `storeAtStart: 0`,
# `stopWaitMs` and `dropMs`, and the stopped build's small object its stop point; after its keep and the check, the
# status's counts and the next build's `classes` line equal those of a new process whose first build is this build's.
# One step for each point (`modules`, `fill`, `links`, `publish`), on two trees on one Lake cache, so that the keep
# reads the link records; and `queued`, in which the build queued behind the first build (as in residentLife's
# twoAtOnce), before that build's keep began.
case_keepStopped() {
  if [ -n "${RESIDENT_WATCH_STEP:-}" ]; then
    CASE=$CASE.$RESIDENT_WATCH_STEP
    if [ "$RESIDENT_WATCH_STEP" = queued ]; then steps_keepStopped_queued
    else steps_keepStopped_at "$RESIDENT_WATCH_STEP"; fi
    return
  fi
  subruns RESIDENT_WATCH_STEP step modules fill links publish queued
}
steps_keepStopped_at() {
  enter plain
  shared_trees
  export LAKE_RESIDENT_WATCH_HOLD_KEEP=$1:$CASE_DIR/keep.go
  held_keep_build
  # The hold gives no sign that the keep has reached it; the keep of these five modules reaches each point within
  # milliseconds of the build's `exit` frame
  sleep 3
  stopping_build
  keep_stopped_after "$1"
}
steps_keepStopped_queued() {
  local first second
  enter targets
  export LAKE_RESIDENT_WATCH_HOLD_KEEP=fill:$CASE_DIR/keep.go
  local_build --
  rm -f "$CASE_DIR/held.started" "$CASE_DIR/go"
  start_build -- hold
  first=$RB_PID
  wait_file "$CASE_DIR/held.started" 120 || { touch "$CASE_DIR/go"; collect "$first"; cat "$RB_OUT"; fail "$CASE: hold did not start"; }
  WB_FROM=$(fsize "$LAKE_RESIDENT_WATCH_LOG")
  WOBJ_FOR=
  start_build --
  second=$RB_PID
  if resident_on && ! poll 30 grep -q 'waiting for another Lake process' "${CLIENT_OUTPUTS[$second]}"; then
    wfail "client $second gave no waiting line behind client $first"
  fi
  # The second build's stop request then comes at least 2 s before the first build's keep begins
  sleep 2
  touch "$CASE_DIR/go"
  collect "$first"
  cat "$RB_OUT"
  want_exit 0
  expect_resident "$first"
  collect "$second"
  cat "$RB_OUT"
  want_exit 0
  expect_resident "$second"
  if resident_on; then BUILDER=$(builder_of "$second"); fi
  # The stop came before the keep began, so the keep stops at its first stop point, before the hold at `fill` or at it
  keep_stopped_after 'modules|fill'
}
# held_keep_build: the process's first build, whose keep the case holds, read without waiting for the process to read
# idle (as `wb` would)
held_keep_build() {
  build --
  cat "$RB_OUT"
  want_exit 0
  expect_resident "$RB_PID"
  lw first 0
  if resident_on; then BUILDER=$(builder_of "$RB_PID"); fi
}
# stopping_build: a build that comes while the keep of the build before it is held, which must end within 120 s
# (`build`), the hold's file still absent
stopping_build() {
  WB_FROM=$(fsize "$LAKE_RESIDENT_WATCH_LOG")
  WOBJ_FOR=
  build --
  cat "$RB_OUT"
  want_exit 0
  expect_resident "$RB_PID"
  if resident_on; then BUILDER=$(builder_of "$RB_PID"); fi
}
# keep_stopped_after POINTS: the last build stopped the held keep of the build before it at one of POINTS (a `jq`
# regular expression's alternation): keepStopped's assertions on the two builds' lines and objects and the
# keepStopped line; then the hold's file appears, and after the last build's keep and the check, the status's counts
# and the next build's `classes` line are held to those of a new process whose first build is the last build's
keep_stopped_after() {
  local points=$1 stop='[]' line='[]' counts classes
  lw setup 0
  wstopped true
  if resident_on; then
    stop=$(jq -c -s 'map(select(.kind == "build" and .stopped == true))' "$LAKE_RESIDENT_WATCH_LOG" 2>/dev/null) ||
      stop='[]'
    wexp "stopped build objects" "$(jq -r 'length' <<<"$stop")" 1
    wexp "the stopped build's stopPoint, one of $points" \
      "$(jq -r --arg p "^($points)$" '.[0].stopPoint // "" | test($p)' <<<"$stop")" true
    wexp "the stopped build's object gives a module list" "$(jq -r '.[0] // {} | has("modules")' <<<"$stop")" false
    line=$(jq -c -s 'map(select(.kind == "keepStopped"))' "$LAKE_RESIDENT_WATCH_LOG" 2>/dev/null) || line='[]'
    wexp "keepStopped lines" "$(jq -r 'length' <<<"$line")" 1
    wexp "the keepStopped line's point" "$(jq -r '.[0].point // "none"' <<<"$line")" \
      "$(jq -r '.[0].stopPoint // "none"' <<<"$stop")"
    wexp "the keepStopped line's requestAt, not after its at" \
      "$(jq -r '.[0] // {} | (.requestAt | type) == "number" and (.at | type) == "number" and .requestAt <= .at' \
        <<<"$line")" true
  fi
  touch "$CASE_DIR/keep.go"
  resident_on || return 0
  wobj
  wexp "client $RB_PID: storeAtStart" "$(wq '.storeAtStart // "none"')" 0
  wexp "client $RB_PID: stopWaitMs and dropMs" \
    "$(wq '[.stopWaitMs, .dropMs] | map(type == "number" and . >= 0) | all')" true
  # In `queued` the stop request came 2 s before the keep began: the wait for the stop counts none of that
  wexp "client $RB_PID: stopWaitMs below 1000" "$(wq '.stopWaitMs < 1000')" true
  wexp "client $RB_PID: startAt, not before the keepStopped line's at" "$(jq -r --argjson s "$(wq '.startAt // null')" \
    '.[0].at as $a | ($s | type) == "number" and ($a | type) == "number" and $s >= $a' <<<"$line")" true
  wait_watch_on
  rstatus
  counts=$(status_counts)
  wb0 --
  classes=$(start_classes)
  restart_process
  wb0 --
  wait_watch_on
  rstatus
  wexp "status's counts after the keep and the check, against a new process's after its first build" \
    "$counts" "$(status_counts)"
  wb0 --
  wexp "the next build's classes line, against a new process's second build's" "$classes" "$(start_classes)"
}

# A second build, after an edit of W.A, comes after the first build's keep and before the check (the walk held before
# its first watch): the check that follows reads the second build's keep, not the first's. Its `start` line gives the
# second build's invocation, and the third build's watch fields and `classes` line equal those of a new process whose
# only keep was the second build's (a copy of the tree with the same edit, built once by a new process).
case_checkNewest() {
  local second_inv fields classes
  enter plain
  export LAKE_RESIDENT_WATCH_HOLD_WALK=$CASE_DIR/walk.go
  local_build --
  wb0 --
  lw first 0
  watch_phase setup checking on
  put W/A.lean 'def a : Nat := 2\n'
  wb0 --
  lw setup 0
  if resident_on; then wobj; second_inv=$(wq '.invocation // "none"'); fi
  touch "$CASE_DIR/walk.go"
  wait_watch_on
  resident_on || return 0
  if [ "$second_inv" = none ]; then wfail "client $RB_PID: its object gives no invocation"; fi
  wexp "the check's first start line: the invocation of the keep that it reads" \
    "$(jq -r -s 'map(select(.kind == "check" and .step == "start")) | .[0].invocation // "none"' \
      "$LAKE_RESIDENT_WATCH_LOG")" \
    "$second_inv"
  wb0 --
  fields=$(watch_fields)
  classes=$(start_classes)
  restart_process
  unset LAKE_RESIDENT_WATCH_HOLD_WALK
  CASE_SUB=ref enter plain
  local_build --
  put W/A.lean 'def a : Nat := 2\n'
  wb0 --
  wait_watch_on
  wb0 --
  wexp "the third build's watch fields, against a new process's second build's" "$fields" "$(watch_fields)"
  wexp "the third build's classes line, against a new process's second build's" "$classes" "$(start_classes)"
}

# After the check has ended (the watch `on`), a build that comes during the keep of the build before it waits for that
# keep, and is then `on`: the case holds that keep at `fill` until it makes the hold's file.
case_keepWaitOn() {
  local second
  enter plain
  export LAKE_RESIDENT_WATCH_HOLD_KEEP=fill:$CASE_DIR/keep.go
  touch "$CASE_DIR/keep.go"
  warm --
  rm "$CASE_DIR/keep.go"
  build --
  cat "$RB_OUT"
  want_exit 0
  expect_resident "$RB_PID"
  lw on 5 0 0
  WB_FROM=$(fsize "$LAKE_RESIDENT_WATCH_LOG")
  WOBJ_FOR=
  start_build --
  second=$RB_PID
  sleep 2
  if resident_on && not_running "$second"; then
    wfail "client $second ended while the keep of the build before it was held, after the check had ended"
  fi
  touch "$CASE_DIR/keep.go"
  collect "$second"
  cat "$RB_OUT"
  want_exit 0
  expect_resident "$RB_PID"
  lw on 5 0 0
  wstopped false
}

# A build's keep holds no kept results until it publishes them: held at `fill` (LAKE_RESIDENT_WATCH_HOLD_KEEP), another
# process makes the module W.New and removes W.A's shared library (W precompiles its modules, and W.B, which imports
# W.A, loads it), and a status query drains their events. The new source names W's `modules` key and the library names
# W.A and its link keys, so the next build builds W.New and links W.A's library again, as a fresh Lake does.
case_newDuringKeep() {
  local so
  enter plain
  sed -i '/^name = "W"$/a precompileModules = true' lakefile.toml
  export LAKE_RESIDENT_WATCH_HOLD_KEEP=fill:$CASE_DIR/keep.go
  touch "$CASE_DIR/keep.go"
  warm --
  so=$TREE/.lake/build/lib/lean/watch_W_A.$SHARED_LIB_EXT
  test_exp -f "$so"
  rm "$CASE_DIR/keep.go"
  build --
  cat "$RB_OUT"
  want_exit 0
  expect_resident "$RB_PID"
  lw on - -
  # The keep reaches `fill` within milliseconds of the build's `exit` frame, after the build's last drain
  sleep 2
  put W/New.lean 'def new : Nat := 1\n'
  rm "$so"
  rstatus
  if resident_on; then
    grep -qxF "named $TREE/W/New.lean" <<<"$ST_OUT" ||
      wfail "the status's drain during the held keep does not name $TREE/W/New.lean"
    grep -qxF "named $so" <<<"$ST_OUT" || wfail "the status's drain during the held keep does not name $so"
  fi
  touch "$CASE_DIR/keep.go"
  against_fresh --first new_during_keep_named --
  test_exp -f "$so"
}
new_during_keep_named() {
  named_new W:modules W.New "$TREE/W/New.lean"
  wunit 'W.A:dynlib' named
}

# The artifact cache on, so that the tree's link record has lines for the keep to read: a build with the watch `on` that
# checks W.A, whose `.olean` has a third link outside the tree (its cache entry is the second; made before that build,
# so its keep counts it), keeps W.A `linked`, and the next build checks it (`linked`). Steps: `alone`, the next build
# after that keep; `queued`, the next build's client connects while that keep is held at `fill`: with the watch `on` the
# stop that it requests ends no part of the keep (`keepGoing`), its read of the link records included.
case_linkedQueued() {
  if [ -n "${RESIDENT_WATCH_STEP:-}" ]; then
    CASE=$CASE.$RESIDENT_WATCH_STEP
    steps_linkedQueued "$RESIDENT_WATCH_STEP"
    return
  fi
  subruns RESIDENT_WATCH_STEP step alone queued
}
steps_linkedQueued() {
  local from first objs got
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  enter plain
  export LAKE_RESIDENT_WATCH_HOLD_KEEP=fill:$CASE_DIR/keep.go
  touch "$CASE_DIR/keep.go"
  warm --
  mkdir -p "$CASE_DIR/outside"
  ln "$(olean W.A)" "$CASE_DIR/outside/A.olean"
  # An attribute event names W.A: the build checks it and writes no output, so its keep reads the linked `.olean`
  touch W/A.lean
  if [ "$1" = queued ]; then rm "$CASE_DIR/keep.go"; fi
  from=$(fsize "$LAKE_RESIDENT_WATCH_LOG")
  build --
  cat "$RB_OUT"
  want_exit 0
  expect_resident "$RB_PID"
  lw on - -
  first=$RB_PID
  if [ "$1" = queued ]; then
    start_build --
    # No sign tells that the client has asked for the turn; its connect, `hello` and `build` frame take milliseconds
    sleep 2
    if resident_on && not_running "$RB_PID"; then
      wfail "client $RB_PID ended while the keep of client $first's build was held"
    fi
    touch "$CASE_DIR/keep.go"
    collect "$RB_PID"
  else
    # The process reads idle once the keep has ended, so that no stop comes during it
    settle
    build --
  fi
  cat "$RB_OUT"
  want_exit 0
  expect_resident "$RB_PID"
  lw on - -
  resident_on || return 0
  settle
  objs=$(tail -c +$((from + 1)) "$LAKE_RESIDENT_WATCH_LOG" |
    jq -c -s 'map(select(.kind == "build" and (.stopped | not)))' 2>/dev/null) || objs='[]'
  wexp "client $first's keep: records that rule 9's read read, at least 1" \
    "$(jq -r '(.[0].keep.records // 0) >= 1' <<<"$objs")" true
  wexp "client $first's keep: linked units" "$(jq -r '.[0].keep.linked // "none"' <<<"$objs")" 1
  got=$(jq -r '[.[1].modules[]? | select(.module == "W.A")] | .[0] // {} | "\(.outcome) \(.reason)"' <<<"$objs")
  case $got in
    'checked linked' | 'built linked') ;;
    *) wfail "client $RB_PID: W.A's outcome and reason: want checked or built, linked; got $got" ;;
  esac
}

# A write by another process during the build, after the build reached the module (the target `hold` waits, once
# `T.M` is built, for `go`): this build uses the module as it was; the next build checks it.
case_editDuringBuild() {
  enter targets
  warm --
  local before
  before=$(sha256sum "$(olean T.M)" | cut -d' ' -f1)
  rm -f "$CASE_DIR/held.started" "$CASE_DIR/go"
  WB_FROM=$(fsize "$LAKE_RESIDENT_WATCH_LOG")
  WOBJ_FOR=
  start_build -- hold
  local held=$RB_PID
  wait_file "$CASE_DIR/held.started" 120 || { touch "$CASE_DIR/go"; collect "$held"; cat "$RB_OUT"; fail "$CASE: hold did not start"; }
  put T/M.lean 'def m : Nat := 5\n'
  touch "$CASE_DIR/go"
  collect "$held"
  cat "$RB_OUT"
  want_exit 0
  expect_resident "$RB_PID"
  test_exp "$(sha256sum "$(olean T.M)" | cut -d' ' -f1)" = "$before"
  wtable
  wmod T.M reused
  against_fresh -- T
  wmod T.M dirty named
  # The watch's event names the source; a watch that dropped a build's events would leave it to the build start's
  # `lstat` (`by: stat`)
  wnamed "$TREE/T/M.lean" watch
}

# during_hold COMMAND...: a build of `hold`, which waits once `T.M` is built; COMMAND runs while it waits, as another
# process's write during the build, after the build reached `T.M`
during_hold() {
  rm -f "$CASE_DIR/held.started" "$CASE_DIR/go"
  WB_FROM=$(fsize "$LAKE_RESIDENT_WATCH_LOG")
  WOBJ_FOR=
  start_build -- hold
  local held=$RB_PID
  wait_file "$CASE_DIR/held.started" 120 || { touch "$CASE_DIR/go"; collect "$held"; cat "$RB_OUT"; fail "$CASE: hold did not start"; }
  "$@"
  touch "$CASE_DIR/go"
  collect "$held"
  cat "$RB_OUT"
  want_exit 0
  expect_resident "$RB_PID"
  wtable
}

# Another process changes a kept file of T.M that no stat reads, during the build, after the build reached T.M: first
# it removes T.M's `.olean`, then it rewrites T.M's `.trace` in place (the same file, another text). The held build
# served T.M from the kept results, and for a unit that a build served the keep reads none of its outputs, traces or
# `.hash` files, so only the watch's event names T.M for the next build, which restores the `.olean` and builds again
# after the rewritten trace as a fresh Lake does.
case_outputRemovedDuringBuild() {
  enter targets
  warm --
  during_hold rm "$(olean T.M)"
  wmod T.M reused
  against_fresh -- T
  wmod T.M dirty named
  # That build wrote T.M's outputs, so its own writes name T.M at the next build, which keeps it again
  wb0 -- T
  wmod T.M dirty named
  local trace
  trace=$(olean T.M)
  trace=${trace%.olean}.trace
  test_exp -f "$trace"
  during_hold rewrite_in_place "$trace"
  wmod T.M reused
  against_fresh -- T
  wmod T.M dirty named
}
rewrite_in_place() { chmod u+w "$1"; printf '{}\n' > "$1"; }

# A build's start, from its drain until its build acts on what the watch names: the plain package with a dependency
# `dep` that has no module, whose `source.stamps` the case makes a FIFO, so that the start waits for its read until the
# case's writer closes it. In that wait another process removes W.A's `.olean` and the timer drains every 500 ms: the
# build restores the `.olean`, as a fresh Lake's build does.
case_drainDuringStart() {
  local fifo held
  enter plain
  printf '\n[[require]]\nname = "dep"\npath = "dep"\n' >> lakefile.toml
  mkdir -p dep/.lake/build
  put dep/lakefile.toml 'name = "dep"\n'
  warm --
  if ! resident_on; then
    rm "$(olean W.A)"
    against_fresh --
    return 0
  fi
  fifo=$TREE/dep/.lake/build/source.stamps
  rm -f "$fifo"
  mkfifo "$fifo"
  fifo_writer "$fifo"
  WB_FROM=$(fsize "$LAKE_RESIDENT_WATCH_LOG")
  WOBJ_FOR=
  start_build --
  held=$RB_PID
  wait_file "$CASE_DIR/fifo.ready" 120 || {
    touch "$CASE_DIR/fifo.go"
    collect "$held"
    cat "$RB_OUT"
    fail "$CASE: the build's start did not read $fifo"
  }
  rm "$(olean W.A)"
  sleep 2
  touch "$CASE_DIR/fifo.go"
  collect "$held"
  cat "$RB_OUT"
  want_exit 0
  expect_resident "$RB_PID"
  rm -f "$fifo"
  [ -s "$(olean W.A)" ] || fail "$CASE: W.A's .olean, removed during the build's start, is missing after the build"
  wtable
  lw on - -
  wmod W.A built named
  against_fresh --
}
# fifo_writer FIFO: in the background, once a reader opens FIFO, opens it for writing and holds it open, writing
# nothing, until CASE_DIR/fifo.go exists (at most 120 s), so that the reader's read waits; writes CASE_DIR/fifo.ready
# once it holds it
fifo_writer() {
  rm -f "$CASE_DIR/fifo.ready" "$CASE_DIR/fifo.go"
  "$PYTHON" -c 'import errno, os, sys, time
fifo, ready, go = sys.argv[1:4]
deadline = time.monotonic() + 120
fd = None
while fd is None and not os.path.exists(go) and time.monotonic() < deadline:
    try:
        fd = os.open(fifo, os.O_WRONLY | os.O_NONBLOCK)
    except OSError as e:
        if e.errno != errno.ENXIO:
            raise
        time.sleep(0.01)
if fd is None:
    sys.exit(1)
open(ready, "w").close()
while not os.path.exists(go) and time.monotonic() < deadline:
    time.sleep(0.01)
os.close(fd)' "$1" "$CASE_DIR/fifo.ready" "$CASE_DIR/fifo.go" &
  FIFO_PID=$!
  track_bg "$FIFO_PID"
}

# A module that a build compiled is checked at the next build and reused at the one after.
case_ownWrites() {
  enter plain
  warm --
  put W/A.lean 'def a : Nat := 2\n'
  wb0 --
  wmod W.A dirty named
  against_fresh --
  lw on - -
  wmod W.A dirty named
  against_fresh --
  lw on 5 0 0
}

# ownWrites with the artifact cache on (the other cases run with it off), its restore on here and unset in
# ownWritesCacheNoRestore: an edit of W.A, which W.B and W import, then a build that compiles them, then two no-change
# builds. The second reuses each module that the edit's build compiled, and each build's result is a fresh Lake's,
# whose Lake cache is a copy of its own (`against_fresh`), so that no link of a shared cache enters.
case_ownWritesCache() {
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  steps_ownWritesCache
}
case_ownWritesCacheNoRestore() {
  export LAKE_ARTIFACT_CACHE=true
  unset LAKE_RESTORE_ARTIFACTS
  steps_ownWritesCache
}
steps_ownWritesCache() {
  enter plain
  warm --
  settle
  put W/A.lean 'def a : Nat := 2\n'
  against_fresh --
  wmod W.A built named
  wmod W.B built
  wmod W built
  against_fresh --
  against_fresh --
  wreused W.A W.B W
}

# Modules compiled to objects, whose keys reach no function of the lakefile (natives, with the artifact cache on and
# restoring: L.M and L.R, whose objects the executable `app` links, and N.A, whose object N's
# static library takes): the background check after the first build reruns each object's function in check-only mode,
# with the object's key on the call stack as a build fetches it (the artifact cache names the key in its lookup), finds
# it up to date and keeps the units, so the next build reuses them, as a fresh Lake builds the tree; P.A, whose dynlib
# fetches the extern library natc, is dropped. Then, each after a build that loads the workspace again and with the walk
# held: L.M's object replaced by a file with other bytes makes the check drop L.M; N.A's object changed in place with its
# modification time kept, so that the rerun sees the cache entry's file and time and only the kept candidates'
# identities show the change, makes the check drop N.A.
case_checkKeepsCompiled() {
  local o entry before
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  enter natives
  export LAKE_RESIDENT_WATCH_HOLD_WALK=$CASE_DIR/walk.go
  local_build --
  wb0 --
  lw first 0
  touch "$CASE_DIR/walk.go"
  wait_watch_on
  check_dropped P.A
  check_kept +L +L.M +L.R +N.A
  against_fresh --
  wreused L L.M L.R N.A
  rm "$CASE_DIR/walk.go"
  against_fresh -- -R
  lw reload 0
  o=.lake/build/ir/L/M.c.o.export
  test_exp -f "$o"
  # A new file, so that the cache entry that the object is a link to keeps its bytes
  cp "$o" "$o.new"
  chmod u+w "$o.new"
  printf 'x' >> "$o.new"
  mv -f "$o.new" "$o"
  touch "$CASE_DIR/walk.go"
  wait_watch_on
  check_dropped +L.M
  rm "$CASE_DIR/walk.go"
  against_fresh -- -R
  lw reload 0
  o=.lake/build/ir/N/A.c.o.export
  entry=$LAKE_CACHE_DIR/artifacts/$(cat "$o.hash").o
  [ "$o" -ef "$entry" ] ||
    fail "$CASE: $o is not the file of its cache entry $entry (no hard link to the cache?): the in-place change needs it"
  # The cache entry's modification time is a rerun's trace time: kept as it was, only the size and the change time,
  # which the kept candidates' identities hold, show the change
  before=$(stat -c '%i %h %y' -- "$o")
  touch -r "$o" "$CASE_DIR/object.time"
  chmod u+w "$o"
  printf 'x' >> "$o"
  touch -m -r "$CASE_DIR/object.time" "$o"
  test_exp "$(stat -c '%i %h %y' -- "$o")" = "$before"
  test_exp "$o" -ef "$entry"
  touch "$CASE_DIR/walk.go"
  wait_watch_on
  check_dropped +N.A
}

# subruns VAR NOUN ITEM...: runs this script once for each ITEM, with VAR set to it, and prints each run's exit; the
# case fails after the last run where any failed
subruns() {
  local var=$1 noun=$2 item rc failed=()
  shift 2
  for item in "$@"; do
    rc=0
    (cd "$RESIDENT_TEST_DIR" && export "$var=$item" && ./test.sh) || rc=$?
    echo "residentWatch $CASE $noun $item: exit $rc"
    if [ "$rc" != 0 ]; then failed+=("$item"); fi
  done
  if [ ${#failed[@]} -gt 0 ]; then fail "$CASE: ${noun}s ${failed[*]} failed"; fi
}

# A package's stamp files (`.lake/build/source.stamps` and `outputs.stamps`), which a module's check reads, trusting a
# record that matches the current identity of what it describes. A write of either file by another process names every
# kept module of the package at the next build's start (`by: stat`, the file as its path), so that each check reads the
# file again, as a fresh Lake does; the process's own writes name nothing. Each step runs in a tree and a process of
# its own, from a warm build of sources at least 2 s old when the warm builds read them, so that Lake recorded them
# (`maySourceStamp`):
# (a) W.A's record in source.stamps gets another hash, its identity kept (sourceStamp's `plant`): a `--no-build` build
#     takes the record and fails, as a fresh Lake's does;
# (b) W.A's record in outputs.stamps (the artifact cache on) gets another inode for its first output;
# (c) only this process's stamps update, with every compiled output already up to date, then a no-change build that
#     reuses every module;
# (d) a build held where its writer would open the lock of source.stamps (StampsHold.c, preloaded before the process
#     starts), while another process plants W.A's record; the write then merges that record into the file, and the
#     next build names the package's modules and builds W.A after the record, as a fresh Lake does. Its copy's W.A
#     record gets the copy's identity before the fresh build, so that both builds take the planted record.
# Further steps cover disappearance/reappearance, settled reuse after one external write, observation before the
# asynchronous read, reload, an unchanged symlink to a changed external target, non-regular paths and selected
# metadata/lock/rename failures. A no-op writer must not adopt an externally changed identity either.
# `--no-build` is a field of the build's configuration, so (a) and (b) keep the results of a `--no-build` build first:
# after a build without it, every module would be checked (`watch: options`).
case_stampsWritten() {
  if [ -n "${RESIDENT_WATCH_STEP:-}" ]; then
    CASE=$CASE.$RESIDENT_WATCH_STEP
    "steps_stampsWritten_$RESIDENT_WATCH_STEP"
    return
  fi
  subruns RESIDENT_WATCH_STEP step a b c d absence readOrder reload symlink directory metadata lock rename noop
}
# stamp FILE OP KEY: `get` (to standard output; fails where KEY has no record), `put` (from standard input) or `del` the
# record of module KEY in the stamp file FILE, written as another process writes it: a temporary file renamed over
# FILE, without its lock (`../stamps.lean`, `writeStampFile`)
stamp() { lean --run "$RESIDENT_TEST_DIR/../stamps.lean" "$2" "$1" "$3"; }
# plant FILE KEY N VALUE [TEXT]: field N of the first line of KEY's record in the stamp file FILE becomes VALUE; where KEY
# has no record, that of TEXT (printf's format; else the case fails)
plant() {
  if ! stamp "$1" get "$2" > "$CASE_DIR/record.old"; then
    [ -n "${5:-}" ] || fail "$CASE: $2 has no record in $1"
    # shellcheck disable=SC2059
    printf "$5" > "$CASE_DIR/record.old"
  fi
  awk -v n="$3" -v v="$4" 'NR == 1 { $n = v } { print }' "$CASE_DIR/record.old" | stamp "$1" put "$2" ||
    fail "$CASE: could not write $2's record in $1"
}
# named_stamps FILE: the last build, with the watch `on`, names FILE `by: stat` and checks every module of the plain
# fixture's package as `named`
named_stamps() {
  local f=$1 m
  wexp "client $RB_PID: watch" "$(rfield "$RB_PID" watch)" on
  wnamed "$f" stat
  for m in W W.A W.B W.C Warn; do wmod "$m" dirty named; done
}
# copy_planted_source: the fresh tree's W.A record keeps its planted hash and header, but records the copy's identity.
# Otherwise no source stamp would match a copy (new inodes and status-change times), and its check would ignore the
# plant. This is `sourceStampIdentity` (Build/Infos.lean), for the plain fixture's W.A.
copy_planted_source() {
  stamp "$FRESH_TREE/.lake/build/source.stamps" get W.A > "$CASE_DIR/record.copy"
  "$PYTHON" -c 'import os, sys
m = os.stat(sys.argv[1])
ms, mn = divmod(m.st_mtime_ns, 10**9)
cs, cn = divmod(m.st_ctime_ns, 10**9)
with open(sys.argv[2]) as f:
    first, header = f.read().split("\n", 1)
print(first.split(" ", 1)[0], m.st_dev, m.st_ino, m.st_size, ms, mn, cs, cn)
sys.stdout.write(header)' "$FRESH_TREE/W/A.lean" "$CASE_DIR/record.copy" |
    stamp "$FRESH_TREE/.lake/build/source.stamps" put W.A
}
# file_identity FILE: FILE's device, inode, size, and modification and status-change times
file_identity() { stat -c '%d %i %s %y %z' -- "$1"; }
steps_stampsWritten_a() {
  enter plain
  sleep 3
  warm --
  settle
  wb0 -- --no-build
  plant .lake/build/source.stamps W.A 1 0123456789abcdef
  against_here --first "named_stamps $TREE/.lake/build/source.stamps" -- --no-build
  test_exp "$FRESH_EXIT" = 3
}
steps_stampsWritten_b() {
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  enter plain
  warm --
  settle
  wb0 -- --no-build
  plant .lake/build/outputs.stamps W.A 3 1 'none 0 0 0 0 0\n'
  against_here --first "named_stamps $TREE/.lake/build/outputs.stamps" -- --no-build
  against_here -- --no-build
  wall_reused 5
}
steps_stampsWritten_c() {
  local before
  enter plain
  sleep 3
  local_build --
  rm .lake/build/source.stamps
  # The process writes only stamps; its next build has no output-event reason to check any module
  before=$(plain_output_identities)
  wb0 --
  lw first 0
  wait_watch_on
  test_exp -s .lake/build/source.stamps
  test_exp "$(plain_output_identities)" = "$before"
  against_fresh --
  lw on 5 0 0
  wall_reused 5
}
plain_output_identities() {
  local m ext
  for m in W W.A W.B W.C Warn; do
    for ext in olean olean.hash trace; do file_identity "${TREE}/.lake/build/lib/lean/${m//.//}.$ext"; done
  done
}
steps_stampsWritten_d() {
  local held fault=${1:-} prepare=()
  enter plain
  stamps_preload
  sleep 3
  warm --
  settle
  put W/C.lean 'def c : Nat := 4\n'
  arm_stamps_hold
  if [ -n "$fault" ]; then arm_stamps_probe "$fault"; fi
  WB_FROM=$(fsize "$LAKE_RESIDENT_WATCH_LOG")
  WOBJ_FOR=
  start_build --
  held=$RB_PID
  if resident_on; then
    await_stamps_hold "$held"
    if [ "$fault" != lock ]; then plant .lake/build/source.stamps W.A 1 0123456789abcdef; fi
    touch "$STAMPS_HOLD.go"
  fi
  collect "$held"
  cat "$RB_OUT"
  want_exit 0
  expect_resident "$RB_PID"
  wtable
  wmod W.C built named
  if [ -n "$fault" ]; then stamps_probe_hit "$fault"; fi
  rm -f "$STAMPS_PROBE"
  if [ "$fault" != lock ]; then
    if ! resident_on; then plant .lake/build/source.stamps W.A 1 0123456789abcdef; fi
    stamp .lake/build/source.stamps get W.A > "$CASE_DIR/record.now"
    test_exp "$(head -n 1 "$CASE_DIR/record.now" | cut -d ' ' -f 1)" = 0123456789abcdef
    prepare=(--prepare copy_planted_source)
  fi
  against_fresh "${prepare[@]}" --first "named_stamps $TREE/.lake/build/source.stamps" --
}
steps_stampsWritten_lock() { steps_stampsWritten_d lock; }
steps_stampsWritten_rename() { steps_stampsWritten_d rename; }
stamps_preload() {
  test_cmd cc -shared -fPIC -o "$CASE_DIR/stamps-hold.so" "$RESIDENT_TEST_DIR/StampsHold.c" -ldl
  test_cmd cc -shared -fPIC -o "$CASE_DIR/stamps-probe.so" "$RESIDENT_TEST_DIR/StampsProbe.c" -ldl
  # These are variables of the process's key, so they stay constant through the step
  export LD_PRELOAD="$CASE_DIR/stamps-hold.so:$CASE_DIR/stamps-probe.so" \
    STAMPS_HOLD=$CASE_DIR/stamps-hold STAMPS_PROBE=$CASE_DIR/stamps-probe
}
arm_stamps_hold() {
  rm -f "$STAMPS_HOLD.reached" "$STAMPS_HOLD.go"
  if resident_on; then printf '%s %s/source.stamps\n' "$BUILDER" "$(realpath .lake/build)" > "$STAMPS_HOLD"; fi
}
await_stamps_hold() {
  wait_file "$STAMPS_HOLD.reached" 120 || {
    touch "$STAMPS_HOLD.go"
    collect "$1"
    cat "$RB_OUT"
    fail "$CASE: the build's write of source.stamps did not reach the hold"
  }
  test_exp "$(cat "$STAMPS_HOLD.reached")" = "$BUILDER"
}
arm_stamps_probe() {
  rm -f "$STAMPS_PROBE.hit" "$STAMPS_PROBE.stat" "$STAMPS_PROBE.events"
  if resident_on; then
    printf '%s %s/source.stamps %s\n' "$BUILDER" "$(realpath .lake/build)" "$1" > "$STAMPS_PROBE"
  fi
}
stamps_probe_hit() {
  resident_on || return 0
  wexp "selected stamps $1 operation was reached" "$(cat "$STAMPS_PROBE.hit" 2>/dev/null || true)" "$1"
}

# Each source's identity stays unchanged while these stamp-file operations take place
steps_stampsWritten_absence() {
  local f
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  enter plain
  sleep 3
  warm --
  wb0 -- --no-build
  for f in source outputs; do
    cp ".lake/build/$f.stamps" "$CASE_DIR/$f.saved"
    rm ".lake/build/$f.stamps"
    against_here --first "named_stamps $TREE/.lake/build/$f.stamps" -- --no-build
    against_here -- --no-build
    wall_reused 5
    cp "$CASE_DIR/$f.saved" ".lake/build/$f.stamps"
    against_here --first "named_stamps $TREE/.lake/build/$f.stamps" -- --no-build
    against_here -- --no-build
    wall_reused 5
  done
}
steps_stampsWritten_readOrder() {
  enter plain
  stamps_preload
  sleep 3
  warm --
  wb0 -- --no-build
  arm_stamps_probe order
  against_here -- --no-build
  if resident_on; then
    stamps_probe_hit order
    wexp "stamps observation precedes its asynchronous read" "$(head -n 1 "$STAMPS_PROBE.events")" stat
    wexp "asynchronous stamps read was reached" "$(grep -cx read "$STAMPS_PROBE.events" || true)" 1
  fi
  wall_reused 5
}
steps_stampsWritten_reload() {
  enter plain
  sleep 3
  warm --
  wb0 -- --no-build
  # A fresh -R in this same tree would itself rewrite the load's files and force another reload
  wb0 -- --no-build -R
  lw reload 0
  wait_watch_on
  # The build after a `-R` build loads again too (`BuildOptions.sameLoad`): it checks every module
  against_here -- --no-build
  lw reload 0 5
  wait_watch_on
  against_here -- --no-build
  lw on 5 0 0
  wall_reused 5
  plant .lake/build/source.stamps W.A 1 0123456789abcdef
  against_here --first "named_stamps $TREE/.lake/build/source.stamps" -- --no-build
}
steps_stampsWritten_symlink() {
  local before
  enter plain
  sleep 3
  warm --
  wb0 -- --no-build
  mkdir -p "$CASE_DIR/outside"
  mv .lake/build/source.stamps "$CASE_DIR/outside/source.stamps"
  ln -s ../../../outside/source.stamps .lake/build/source.stamps
  wb0 -- --no-build
  test_exp -L .lake/build/source.stamps
  before=$(file_identity .lake/build/source.stamps)
  plant "$CASE_DIR/outside/source.stamps" W.A 1 0123456789abcdef
  test_exp "$(file_identity .lake/build/source.stamps)" = "$before"
  against_here --first "named_stamps $TREE/.lake/build/source.stamps" -- --no-build
  test_exp "$FRESH_EXIT" = 3
  test_exp -L .lake/build/source.stamps
}
steps_stampsWritten_directory() {
  enter plain
  sleep 3
  warm --
  wb0 -- --no-build
  mv .lake/build/source.stamps "$CASE_DIR/source.saved"
  mkdir .lake/build/source.stamps
  against_here --first "named_stamps $TREE/.lake/build/source.stamps" -- --no-build
  against_here --first "named_stamps $TREE/.lake/build/source.stamps" -- --no-build
  rmdir .lake/build/source.stamps
  cp "$CASE_DIR/source.saved" .lake/build/source.stamps
  against_here --first "named_stamps $TREE/.lake/build/source.stamps" -- --no-build
  against_here -- --no-build
  wall_reused 5
}
steps_stampsWritten_metadata() {
  enter plain
  stamps_preload
  sleep 3
  warm --
  wb0 -- --no-build
  rm .lake/build/source.stamps
  against_here --first "named_stamps $TREE/.lake/build/source.stamps" -- --no-build
  against_here -- --no-build
  wall_reused 5
  # EACCES must not compare equal to the confirmed absence that the previous start observed
  arm_stamps_probe metadata
  against_here --first "named_stamps $TREE/.lake/build/source.stamps" -- --no-build
  stamps_probe_hit metadata
  rm -f "$STAMPS_PROBE"
  against_here --first "named_stamps $TREE/.lake/build/source.stamps" -- --no-build
  against_here -- --no-build
  wall_reused 5
}
steps_stampsWritten_noop() {
  local held before
  enter plain
  rm lakefile.toml
  printf 'import Lake\nimport Lake.Build.StampStore\nopen Lake DSL\n\npackage watch\n\n@[default_target]\nlean_lib W where\n  globs := #[.andSubmodules `W]\n\n@[default_target]\nlean_lib Warn\n\ntarget queueStamp pkg : Unit := do\n  let value ← IO.FS.readFile (pkg.dir / ".." / "stamp.value")\n  setStamp (pkg.buildDir / "source.stamps") "W.C" value\n  return Job.pure ()\n' > lakefile.lean
  stamps_preload
  sleep 3
  warm --
  settle
  stamp .lake/build/source.stamps get W.C > "$CASE_DIR/stamp.value"
  arm_stamps_hold
  WB_FROM=$(fsize "$LAKE_RESIDENT_WATCH_LOG")
  WOBJ_FOR=
  start_build -- W Warn queueStamp
  held=$RB_PID
  if resident_on; then
    await_stamps_hold "$held"
    plant .lake/build/source.stamps W.A 1 0123456789abcdef
    before=$(file_identity .lake/build/source.stamps)
    touch "$STAMPS_HOLD.go"
  fi
  collect "$held"
  cat "$RB_OUT"
  want_exit 0
  expect_resident "$RB_PID"
  wtable
  if resident_on; then
    test_exp "$(file_identity .lake/build/source.stamps)" = "$before"
  else
    plant .lake/build/source.stamps W.A 1 0123456789abcdef
  fi
  against_fresh --prepare copy_planted_source --first "named_stamps $TREE/.lake/build/source.stamps" --
}

# An output that has its artifact's hash but that the cache cannot link: W.A's `.olean` replaced by a writable copy of
# the same bytes, with each rename from a `.relink` path failing (cacheRelinkFails' FailRelink.c, preloaded before the
# process starts), so that each check keeps the copy and makes it read-only. That mode change names W.A again, so the
# process checks it at two builds; its `.hash` file keeps its identity (device, inode, size, modification and
# status-change times) between the two checks, and the next build reuses W.A.
case_hashKeptNoLink() {
  local olean entry first second
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  enter plain
  if ! cc -shared -fPIC -o "$CASE_DIR/fail-relink.so" "$RESIDENT_TEST_DIR/../cacheRelinkFails/FailRelink.c"; then
    echo "SKIP: residentWatch hashKeptNoLink: cc did not build the preload that refuses the link"
    return 0
  fi
  export LD_PRELOAD=$CASE_DIR/fail-relink.so
  warm --
  settle
  olean=$(olean W.A)
  entry=$LAKE_CACHE_DIR/artifacts/$(cat "$olean.hash").olean
  test_exp -f "$entry"
  cp "$olean" "$CASE_DIR/copy"
  chmod 644 "$CASE_DIR/copy"
  rm -f "$olean"
  mv "$CASE_DIR/copy" "$olean"
  against_fresh --
  if [ "$(stat -c %i "$olean")" = "$(stat -c %i "$entry")" ]; then
    echo "SKIP: residentWatch hashKeptNoLink: the preload did not refuse the link of $olean to its cache entry"
    return 0
  fi
  wmod W.A dirty
  first=$(file_identity "$olean.hash")
  against_fresh --
  wmod W.A dirty
  second=$(file_identity "$olean.hash")
  test_exp "$second" = "$first"
  against_fresh --
  wmod W.A reused
}

# A build with `-o`: `watch: options`, every module checked, and the file lists every module, as a fresh Lake's. The file
# is a map that Lake writes in its hash map's order (`CacheMap.writeFile`), which the jobs' completion order decides, so
# its version line is compared, then its entry lines sorted, duplicates kept.
case_outputsFile() {
  enter plain
  warm --
  against_fresh -- -o outputs.json
  lw options 0
  if [ "$(head -n 1 outputs.json)" != "$(head -n 1 "$FRESH_TREE/outputs.json")" ] ||
    ! diff <(tail -n +2 outputs.json | sort) <(tail -n +2 "$FRESH_TREE/outputs.json" | sort); then
    echo "--- outputs.json"
    cat outputs.json || true
    echo "--- $FRESH_TREE/outputs.json"
    cat "$FRESH_TREE/outputs.json" || true
    fail "$CASE: outputs.json is not the map of the fresh Lake's outputs.json"
  fi
}

# A `BuildConfig` field that changes a result (`--rehash`): `watch: options`, every module checked.
case_rehash() {
  enter plain
  warm --
  against_fresh -- --rehash
  lw options 0
}

# `-v` after a build without it: the verbosity differs, `watch: options`; the captions are a fresh Lake's `-v` build's.
case_verbosityChange() {
  enter plain
  warm --
  against_fresh -- -v
  lw options 0
}

# `--wfail` after a no-change build whose module warned: the build replays the kept job's warning and fails, as a
# fresh Lake's does.
case_wfailReplay() {
  enter plain
  warm --
  wb0 --
  against_fresh -- --wfail
  test_exp "$RB_EXIT" != 0
  lw on 5 0
  match_text 'declaration uses `sorry`' "$RB_OUT"
}

# A build of one target after a whole build, with `--wfail`, where a module outside that target warned: only the keys
# this build reaches are registered; it passes as a fresh Lake's build of that target does.
case_partialWfail() {
  enter plain
  warm --
  against_fresh -- W --wfail
  lw on 4 0
}

# Between builds with the watch on, status gives the kept store's counts above 0, `watch=on` and the paths
# named since the last build.
case_statusKept() {
  enter plain
  warm --
  wb0 --
  settle
  rstatus
  if ! resident_on; then status_off; return 0; fi
  [ "$ST_EXIT" = 0 ] || fail "$CASE: status exited $ST_EXIT"
  local jobs='' entries=''
  read -r jobs entries <<<"$(status_counts)" || true
  if [ -z "${jobs:-}" ] || [ "$jobs" = 0 ] || [ "$entries" = 0 ]; then
    wfail "status between builds: want jobResults and storeEntries above 0, got: $(head -n 1 <<<"$ST_OUT")"
  fi
  wexp "status's watch line" "$(sed -n 2p <<<"$ST_OUT")" "watch=on named=0"
  put W/A.lean 'def a : Nat := 2\n'
  local i
  for i in $(seq 50); do
    rstatus
    [ "$(sed -n 2p <<<"$ST_OUT")" = "watch=on named=1" ] && break
    sleep 0.1
  done
  wexp "status's watch line after an edit" "$(sed -n 2p <<<"$ST_OUT")" "watch=on named=1"
  wexp "status's named path" "$(sed -n 3p <<<"$ST_OUT")" "named $TREE/W/A.lean"
}

# LAKE_RESIDENT_WATCH=0: no watch, no kept result, and no walk or check: `watch: off`, `reusedModules: 0` and
# `keepStopped: false`, status `jobResults=0 storeEntries=0` between builds, and the watch log has no line of the
# walk, check or stopped keep, and no keep `candidate` line.
case_off() {
  export LAKE_RESIDENT_WATCH=0
  enter plain
  local_build --
  wb0 --
  lw off 0
  wstopped false
  against_fresh --
  lw off 0
  wstopped false
  settle
  if resident_on; then
    wexp "the watch log's setup, check, keepStopped and candidate lines" "$(jq -s \
      'map(select(.kind == "setup" or .kind == "check" or .kind == "keepStopped" or .kind == "candidate")) | length' \
      "$LAKE_RESIDENT_WATCH_LOG")" 0
  fi
  rstatus
  if ! resident_on; then status_off; return 0; fi
  [ "$ST_EXIT" = 0 ] && [[ ${ST_OUT%%$'\n'*} =~ ^jobResults=0\ storeEntries=0\ builds=[0-9]+\ buildCap=[0-9]+$ ]] ||
    fail "$CASE: with the watch off, status between builds must print jobResults=0 storeEntries=0 first"
  [[ ${ST_OUT#*$'\n'} =~ ^memoryReads=[0-9]+\ memoryReadAtMs=[0-9]+\ memoryReadMs=[0-9]+$ ]] ||
    fail "$CASE: status must finish with its memory read counts and times: $ST_OUT"
}

# Config/Module.lean:99–219, with the native fixture's default directories. The fixture's package and module
# components are plain ASCII identifiers, so mkModuleInitializationStem is `natives_<components joined by _>`.
module_paths() {
  local m=$1 rel=${1//.//} ext path
  MOD_PATHS=("$TREE/$rel.lean")
  for ext in olean olean.server olean.private ilean ir.sig ir trace ir.trace usage resolved usekey usepack; do
    path=$TREE/.lake/build/lib/lean/$rel.$ext
    MOD_PATHS+=("$path" "$path.hash")
  done
  for ext in c c.o.export c.o.noexport bc bc.o ltar setup.json irsetup.json; do
    path=$TREE/.lake/build/ir/$rel.$ext
    MOD_PATHS+=("$path" "$path.hash")
  done
  path=$TREE/.lake/build/lib/lean/natives_${m//./_}.$SHARED_LIB_EXT
  MOD_PATHS+=("$path" "$path.hash")
}

# `lake resident status --place`: each file that Lake's path functions give for the natives package's modules,
# libraries and executable, with its owner, and one path of each class that names nothing; for the classes that the
# placement gives by where Lake writes a file, each path that Lake writes, with its class: the workspace's build lock
# (`buildLockFile`), its records and their temporary files (`Build/Context.lean:217`, `Build/Run.lean:487`,
# `Build/ModuleTimes.lean:52, 378`), and the package's stamp files with their locks and temporary files
# (`Config/Module.lean:159-171`, `writeStampFile`, `writeStampChanges`).
case_statusPlace() {
  status_place_default
  restart_process
  CASE_SUB=configured enter natives
  sed_i 's|^package natives$|package natives where\n  buildDir := "custom-build"\n  leanLibDir := "../custom-lean"\n  irDir := "../custom-ir"\n  nativeLibDir := "../custom-native"\n  binDir := "../custom-bin"|' lakefile.lean
  warm -- L
  place_expect "$TREE/custom-lean/L.olean" "module L"
  place_expect "$TREE/custom-ir/L.c" "module L"
  place_expect "$TREE/custom-build/source.stamps" "none stamps"
  place_expect "$TREE/custom-build/outputs.stamps" "none stamps"
  place_expect "$TREE/custom-build/source.stamps.${BUILDER:-$$}.tmp" "none stamps"
  place_expect "$TREE/.lake/usage-digests" "none record"
  place_expect "$TREE/.lake/module-times.tsv" "none record"
  place_expect "$TREE/.lake/build/source.stamps" "none hidden"
}
status_place_default() {
  enter natives
  warm --
  local list=$CASE_DIR/place.txt m f got lib facet base suffix
  local -a MOD_PATHS=() NONE_PATHS=()
  local -A owners=() classes=()
  : > "$list"
  for m in L L.M L.R N N.A P P.A; do
    module_paths "$m"
    printf '%s\n' "${MOD_PATHS[@]}" >> "$list"
  done
  # Config/LeanLib.lean:71–88 and Config/LeanExe.lean:72, including traces and hashes.
  for lib in L N P; do
    for facet in static static.export shared; do
      case "$facet" in
        static) base=$TREE/.lake/build/lib/libnatives_$lib.a ;;
        static.export) base=$TREE/.lake/build/lib/libnatives_$lib.a.export ;;
        shared) base=$TREE/.lake/build/lib/libnatives_$lib.$SHARED_LIB_EXT ;;
      esac
      for suffix in '' .trace .hash; do owners["$base$suffix"]="$lib:$facet"; done
    done
  done
  for suffix in '' .trace .hash; do owners["$TREE/.lake/build/bin/app$suffix"]="app:exe"; done
  printf '%s\n' "${!owners[@]}" >> "$list"
  classes=([notes.txt]=other [lakefile.lean]=load [lake-manifest.json]=load [lean-toolchain]=load
    [.lake/package-overrides.json]=load [.lake/config/0/lakefile.olean]=load [L/.M.lean.swp]=hidden [natc.c]=other
    [.lake/build/include/lean/lean.h]=bootstrap [.lake/build/extra.rsp]=other [.lake/build/extra.filelist]=other
    [.lake/build/lib/lean/L/M.olean.relink]=other [.lake/build/lib/lean/L/M.trace.nobuild]=other
    [Unbuilt.lean]=other [.git/unused]=hidden
    [.lake/build.lock]=lock [.lake/usage-digests]=record [".lake/usage-digests.tmp.${BUILDER:-$$}"]=record
    [.lake/module-times.tsv]=record [".lake/module-times.tsv.${BUILDER:-$$}.tmp"]=record [.lake/build/source.stamps]=stamps
    [.lake/build/outputs.stamps]=stamps [.lake/build/source.stamps.lock]=stamps [.lake/build/outputs.stamps.lock]=stamps
    [".lake/build/source.stamps.${BUILDER:-$$}.tmp"]=stamps [".lake/build/outputs.stamps.${BUILDER:-$$}.tmp"]=stamps)
  NONE_PATHS=("${!classes[@]}")
  for f in "${NONE_PATHS[@]}"; do printf '%s\n' "$TREE/$f" >> "$list"; done
  # `--place` is the watch's reply, asserted only with the process on; with it off, no process answers a status
  if ! resident_on; then rstatus; status_off; return 0; fi
  rstatus -- --place "$list"
  wexp "status --place's exit" "$ST_EXIT" 0
  for m in L L.M L.R N N.A P P.A; do
    module_paths "$m"
    for f in "${MOD_PATHS[@]}"; do
      got=$(awk -F '\t' -v p="$f" '$1 == p { print $2 " " $3 }' <<<"$ST_OUT")
      wexp "--place $f" "$got" "module $m"
    done
  done
  for f in "${!owners[@]}"; do
    got=$(awk -F '\t' -v p="$f" '$1 == p { print $2 " " $3 }' <<<"$ST_OUT")
    [[ $got == "key "*${owners[$f]} ]] || wfail "--place $f: want key ...${owners[$f]}, got $got"
  done
  for f in "${NONE_PATHS[@]}"; do
    got=$(awk -F '\t' -v p="$TREE/$f" '$1 == p { print $2 }' <<<"$ST_OUT")
    wexp "--place $f" "$got" none
    got=$(awk -F '\t' -v p="$TREE/$f" '$1 == p { print (length($3) > 0 && length($4) > 0) }' <<<"$ST_OUT")
    wexp "--place $f has a class and reason" "$got" 1
  done
  for f in "${!classes[@]}"; do
    got=$(awk -F '\t' -v p="$TREE/$f" '$1 == p { print $3 }' <<<"$ST_OUT")
    wexp "--place $f's class" "$got" "${classes[$f]}"
  done
  for f in usage-index locks links quarantine revisions push; do
    place_expect "$LAKE_CACHE_DIR/$f/unused" "none other"
  done
}

# The placement against the captured inotify events (fixtures/events-*.bin) and the fallbacks of an event of a
# descriptor not in the map, an event with no name, and an EACCES and an ENOSPC of inotify_add_watch (Place.lean, on
# the plain TOML package), then the inventory of the placement's classes (`place_inventory`); the kinds `anonymous`
# and `hidden` are `steps_scoped_glob`'s, with Place.lean's check of their watch log.
# The kernel fixtures hold the inotify events that a reader got on Linux while a script wrote, renamed, created and
# deleted files in the watched directories: `events-gvisor.*` under gVisor,
# `events-runc.*` and `inotify-limits-runc.txt` under runc, where the filler files that made the queue overflow are
# cut and the IN_Q_OVERFLOW event kept. The `record-*.jsonl` fixtures are written by hand.
case_placeFixtures() {
  local kind=${RESIDENT_WATCH_PLACE_KIND:-} CHECK_GLOB_FIXTURE=1
  if [ -z "$kind" ]; then
    subruns RESIDENT_WATCH_PLACE_KIND fixture inventory anonymous hidden
    return
  fi
  CASE=$CASE.$kind
  if [ "$kind" != inventory ]; then steps_scoped_glob "$kind"; return; fi
  enter plain
  local_build --
  wb0 --
  lw first 0
  if resident_on; then
    test_cmd "$LAKE" env lean --run "$RESIDENT_TEST_DIR/Place.lean" "$RESIDENT_TEST_DIR/fixtures" "$TREE" ||
      wfail "Place.lean failed against the fixtures"
  fi
  place_inventory
}
# place_inventory: a path of each class of the placement, with the paths that a placement by the file's
# name alone, by library modules alone, by the build directory alone or with every hidden path left out gives `other`
# or another class, each placed by `lake resident status --place` against its tree's process and held to its owner
# (`module <m>`, `key ...`) or class identifier (`none <class>`, with a reason), never the reason's text. `--place`
# places a path with no event mask, so the directory W/D.stamps answers as a path that holds no module
# (`sideNameModule` has its directory event). The artifact cache is on, so that W.A's kept result holds a cache entry.
place_inventory() {
  local list f entry pid
  local -a cache_rows=()
  local -A want=()
  restart_process
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  CASE_SUB=rows enter plain
  rm lakefile.toml
  printf 'import Lake\nopen System Lake DSL\n\npackage watch\n\n@[default_target]\nlean_lib W where\n  globs := #[.andSubmodules `W]\n\n@[default_target]\nlean_lib Warn\n\nlean_lib Only\nlean_lib «usage-digests»\n\nlean_lib G where\n  srcDir := ".lake/build/gen"\n  globs := #[.andSubmodules `G]\n\nlean_exe app where\n  root := `Main\n\ntarget sideFile pkg : FilePath :=\n  return Job.pure (pkg.buildDir / "custom.bin")\n' > lakefile.lean
  mkdir -p W/.wip W/D.stamps .lake/build/gen/G
  put W/.wip/X.lean 'def hiddenX : Nat := 1\n'
  put W/D.stamps/M.lean 'def directoryM : Nat := 1\n'
  put Main.lean 'import W.A\n\n/-! Executable root outside the inventory libraries. -/\ndef main : IO Unit := IO.println a\n'
  put Only.lean '/-! A library with no recursive glob. -/\ndef only : Nat := 1\n'
  put usage-digests.lean '/-! A source with a record-like basename. -/\ndef recordName : Nat := 1\n'
  warm --
  settle
  pid=${BUILDER:-$$}
  want=([lakefile.lean]='none load' [lakefile.toml]='none load' [lake-manifest.json]='none load'
    [lean-toolchain]='none load' [.lake/package-overrides.json]='none load' [.lake/config/0/lakefile.olean]='none load'
    [.lake/build.lock]='none lock' [W/build.lock]='none other'
    [.lake/build/source.stamps]='none stamps' [.lake/build/outputs.stamps]='none stamps'
    [.lake/build/source.stamps.lock]='none stamps' [.lake/build/outputs.stamps.lock]='none stamps'
    [".lake/build/source.stamps.$pid.tmp"]='none stamps' [".lake/build/outputs.stamps.$pid.tmp"]='none stamps'
    [.lake/build/unrelated.stamps]='none other' [W/D.stamps]='none other' [W/D.stamps/M.lean]='module W.«D.stamps».M'
    [.lake/usage-digests]='none record' [".lake/usage-digests.tmp.$pid"]='none record'
    [.lake/module-times.tsv]='none record' [".lake/module-times.tsv.$pid.tmp"]='none record'
    [usage-digests.lean]='module «usage-digests»'
    [.lake/build/include/lean/lean.h]='none bootstrap'
    [.lake/build/lib/lean/W/A.olean.relink]='none other' [.lake/build/lib/lean/W/A.trace.nobuild]='none other'
    [.lake/build/args.rsp]='none other' [.lake/build/args.filelist]='none other' [.lake/build/custom.bin]='none other'
    [.lake/build/lib/lean/W/A.olean]='module W.A' [.lake/build/lib/lean/Main.olean]='module Main'
    [.lake/build/gen/G/New.lean]='module G.New'
    [notes.txt]='none other' [Unbuilt.lean]='none other'
    [.git/config]='none hidden' [Only/.wip/Unused.lean]='none hidden'
    [W/.Hid.lean]='module W.«.Hid»' [W/.wip/X.lean]='module W.«.wip».X')
  entry=$LAKE_CACHE_DIR/artifacts/$(cat "$(olean W.A).hash").olean
  test_exp -f "$entry"
  for f in usage-index locks links quarantine revisions push; do cache_rows+=("$LAKE_CACHE_DIR/$f/unused"); done
  list=$CASE_DIR/place.txt
  printf '%s\n' "$entry" "${cache_rows[@]}" > "$list"
  for f in "${!want[@]}"; do printf '%s\n' "$TREE/$f" >> "$list"; done
  rstatus -- --place "$list"
  if ! resident_on; then status_off; return 0; fi
  wexp "status --place's exit" "$ST_EXIT" 0
  for f in "${!want[@]}"; do place_row "$TREE/$f" "${want[$f]}"; done
  for f in "${cache_rows[@]}"; do place_row "$f" 'none other'; done
  # A cache entry names the unit whose kept result holds it
  f=$(awk -F '\t' -v p="$entry" '$1 == p { print $2 " " $3 }' <<<"$ST_OUT")
  [[ $f == 'key '*'+W.A' ]] || wfail "--place ${entry#"$CASE_DIR"/}: want key ...+W.A, got $f"
}
# place_row PATH 'KIND VALUE': ST_OUT places PATH as KIND VALUE, with a reason where KIND is `none`
place_row() {
  wexp "--place ${1#"$CASE_DIR"/}" "$(awk -F '\t' -v p="$1" '$1 == p { print $2 " " $3 }' <<<"$ST_OUT")" "$2"
  if [[ $2 == 'none '* ]]; then
    wexp "--place ${1#"$CASE_DIR"/} has a reason" \
      "$(awk -F '\t' -v p="$1" '$1 == p { print (length($4) > 0) }' <<<"$ST_OUT")" 1
  fi
}

# The link record's parser against fixture records: each line form, a torn line and another `v` (Record.lean).
case_recordParse() {
  enter plain
  wb0 --
  lw first 0
  resident_on || return 0
  test_cmd "$LAKE" env lean --run "$RESIDENT_TEST_DIR/Record.lean" "$RESIDENT_TEST_DIR/fixtures" ||
    wfail "Record.lean failed against the fixture records"
}

# ============================================================================================================
# Service mode (tests/lake/tests/remoteExec/fake_lean_remote.py)
# ============================================================================================================

service_on() {
  SERVICE=1
  SYSROOT=$("$LAKE" env printenv LEAN_SYSROOT)
}
# lake_beside_lean DIR: DIR becomes a toolchain holding the test's Lake beside Lean, as remoteExec/test.sh's `toolchain`
# makes it, and LAKE its Lake. Lean loads Lake's shared library as a plugin wherever it loads a plugin of the
# workspace, and a service request names that library only under the sysroot, which the test's own Lake's is not.
# Its `bin/lake` is a copy, never a hard link, and the helper fails where the test runner's own `lake`, read before it
# changes anything, is not the same file after the copy, as `toolchain` does: a link moves that file's change time,
# which ends each resident Lake process of a test that runs at the same time.
lake_beside_lean() {
  local sysroot f lake id='device %d, inode %i, links %h, changed %z' before after
  lake=$(command -v "$LAKE")
  before=$(stat -L -c "$id" -- "$lake")
  sysroot=$(lean --print-prefix)
  mkdir -p "$1/bin"
  for f in "$sysroot"/*; do [ "${f##*/}" = bin ] || ln -s "$f" "$1/"; done
  for f in "$sysroot"/bin/*; do [ "${f##*/}" = lake ] || ln -s "$f" "$1/bin/"; done
  cp "$lake" "$1/bin/lake"
  after=$(stat -L -c "$id" -- "$lake")
  [ "$after" = "$before" ] ||
    fail "$CASE: lake_beside_lean changed $lake, the test runner's own lake: before: $before; after: $after"
  LAKE=$1/bin/lake
}

# The watch-on counterpart of residentReuse's serviceLog: a no-change build's LAKE_REMOTE_EXEC_LOG lines and its
# `lake: remote:` line equal a fresh no-change build's, less their times and invocation ids.
case_serviceLog() {
  enter plain
  service_on
  warm --
  : > remote.jsonl
  against_fresh --service --
  lw on 5 0
  test_exp "$(grep '^lake: remote:' "$RB_OUT" | sed -E 's/[0-9.]+ ?m?s\b//g')" = \
    "$(grep '^lake: remote:' "$FRESH_OUT" | sed -E 's/[0-9.]+ ?m?s\b//g')"
}

# An edit of one precompiled module whose link's other objects were reused: the reuse registers each reused native
# artifact again, so the link asks the service, and the remote log, its stats and the trace equal a fresh Lake's.
case_serviceLink() {
  enter plain
  sed -i '/^name = "W"$/a precompileModules = true' lakefile.toml
  lake_beside_lean "$CASE_DIR/toolchain"
  service_on
  warm -- W
  : > remote.jsonl
  put W/A.lean 'def a : Nat := 2\n'
  against_fresh --service -- W
  lw on - -
  wmod W.A dirty named
  wreused W.C
}

# A build with the service down (LAKE_REMOTE_EXEC_FALLBACK=local, the fake's FAKE_DOWN_FILE), then one with it up: the
# first build's results have no service record, so their modules are seeds (`service`), sent to the service as a fresh
# Lake sends them. Lake's own check sends outputs with no record only with the usage cutoff on or from an archive
# (`needServiceRecord`), so the cutoff is on for the whole case.
case_serviceDownUp() {
  export LAKE_USAGE_CUTOFF=1
  enter plain
  service_on
  SVC_FALLBACK=local
  FAKE_DOWN_FILE=$CASE_DIR/down
  touch "$FAKE_DOWN_FILE"
  warm --
  rm "$FAKE_DOWN_FILE"
  : > remote.jsonl
  against_fresh --service --
  lw on - -
  wmod W.A dirty service
}

# Service mode with the usage cutoff off, in a package whose library W is precompiled, so that W.A has a C object that
# the service builds, as in serviceLink: a settling build with the service down compiles W.A's object locally, the
# process's first build, the service still down, replays it and keeps the native key, then a build with the service up.
# The native path sends a file with no service record whenever the build uses the service, with no cutoff or archive
# condition (`Build/RemoteExec.lean:1632-1641`), so W.A is a seed (`service`), and its object goes to the service as a
# fresh Lake sends it, its consumers taking the service's hash.
case_serviceDownUpNative() {
  enter plain
  sed -i '/^name = "W"$/a precompileModules = true' lakefile.toml
  lake_beside_lean "$CASE_DIR/toolchain"
  service_on
  SVC_FALLBACK=local
  FAKE_DOWN_FILE=$CASE_DIR/down
  touch "$FAKE_DOWN_FILE"
  warm -- W
  # The precondition: W.A's object was built with the service down, so its trace holds no service record
  local t traces=0
  for t in .lake/build/ir/W/A.c.o.export.trace .lake/build/ir/W/A.c.o.noexport.trace; do
    [ -f "$t" ] || continue
    traces=$((traces + 1))
    test_exp "$(jq -r 'has("remote")' "$t")" = false
  done
  test_exp "$traces" -ge 1
  rm "$FAKE_DOWN_FILE"
  : > remote.jsonl
  against_fresh --service -- W
  lw on - -
  wmod W.A dirty service
}

# A variable of LAKE_RESIDENT_ENV_IGNORE that only reports read (LAKE_REMOTE_EXEC_LOG) changes: the build reuses, and
# the new log file gets each reused module's line again.
case_ignoredReportVar() {
  export LAKE_RESIDENT_ENV_IGNORE=LAKE_REMOTE_EXEC_LOG
  enter plain
  service_on
  warm --
  SVC_LOG=remote-2.jsonl
  against_fresh --service --
  lw on 5 0
}

# A variable of LAKE_RESIDENT_ENV_IGNORE that a kept key's result reads (LAKE_USAGE_CUTOFF) changes: `watch: options`,
# every module checked.
case_ignoredResultVar() {
  export LAKE_RESIDENT_ENV_IGNORE=LAKE_USAGE_CUTOFF
  enter plain
  warm LAKE_USAGE_CUTOFF=0 --
  against_fresh LAKE_USAGE_CUTOFF=1 --
  lw options 0
}

# The test settings that the key leaves out come from the environment of a build: the walk's holds
# (LAKE_RESIDENT_WATCH_HOLD_RETIRED, LAKE_RESIDENT_WATCH_HOLD_NOTIFY) from that of the build whose end starts the walk,
# the load's (LAKE_RESIDENT_HOLD_LOAD) from that of the build that loads, and the exit's (LAKE_RESIDENT_HOLD_EXIT) from
# that of the build that the process applied last. Every build of the case sets the same LAKE_RESIDENT_IDLE_LOG, which
# the key holds. A client with no hold starts the process, then a reload (`-R`) by a client that sets all four runs in
# that process: its load signals its hold (`load.go.held`) and passes it, as the hold's file exists, and the walk that
# its end starts holds after its first read of the retired watches' events (a `retiredHeld` line, no `published` line,
# the status `setup`), then, released there, publishes and holds before its notify (the status `checking`, no `check`
# line). With every file removed, a build with none, which loads again after the reload, runs in the same process as a
# fresh Lake's; its load signals no hold, and its walk holds nowhere. Last, a build that sets the exit's hold alone runs
# in that process too, and the exit that SIGTERM then decides waits once it is logged; released before the idle
# deadline, it ends the process, whose one decision in the idle log is `sigterm`.
case_ignoredHoldVars() {
  local starter start decisions
  enter plain
  export LAKE_RESIDENT_IDLE_LOG=$CASE_DIR/idle-decisions.jsonl
  warm --
  starter=$BUILDER
  wexp "client $RB_PID: newProcess" "$(rfield "$RB_PID" newProcess)" true
  touch "$CASE_DIR/load.go" "$CASE_DIR/exit.go"
  wb0 "LAKE_RESIDENT_WATCH_HOLD_RETIRED=$CASE_DIR/retired.go" "LAKE_RESIDENT_WATCH_HOLD_NOTIFY=$CASE_DIR/notify.go" \
    "LAKE_RESIDENT_HOLD_LOAD=$CASE_DIR/load.go" "LAKE_RESIDENT_HOLD_EXIT=$CASE_DIR/exit.go" -- -R
  lw reload 0
  if resident_on; then
    wexp "client $RB_PID: newProcess" "$(rfield "$RB_PID" newProcess)" false
    wexp "client $RB_PID: builder, against the process that the client with no hold started" "$BUILDER" "$starter"
    wexp "client $RB_PID: the load's hold signalled" "$(test -e "$CASE_DIR/load.go.held" && echo yes)" yes
    RETIRED_FROM=$WB_FROM
    poll 60 retired_seen retiredHeld 0 ||
      wfail "no retiredHeld line within 60 s of client $RB_PID's reload, which set LAKE_RESIDENT_WATCH_HOLD_RETIRED"
    sleep 1
    wexp "the published line's droppedEvents with the walk held after its retired read" \
      "$(retired_step published 0)" none
    wexp "status's watch with the walk held after its retired read" "$(watch_value)" setup
    touch "$CASE_DIR/retired.go"
    watch_phase checking on
    poll 10 published_since || wfail "no published line of a walk after client $RB_PID's build"
    sleep 1
    wexp "check lines after client $RB_PID's build, with the walk's task held before its notify" \
      "$(tail -c +$((WB_FROM + 1)) "$LAKE_RESIDENT_WATCH_LOG" | jq -s 'map(select(.kind == "check")) | length')" 0
    wexp "status's watch with the walk's task held before its notify" "$(watch_value)" checking
    touch "$CASE_DIR/notify.go"
    wait_watch_on
  fi
  rm -f "$CASE_DIR/retired.go" "$CASE_DIR/notify.go" "$CASE_DIR/load.go" "$CASE_DIR/load.go.held" "$CASE_DIR/exit.go"
  against_fresh --
  lw reload 0
  wait_watch_on
  resident_on || return 0
  wexp "client $RB_PID: builder, against the process that the client with no hold started" "$BUILDER" "$starter"
  RETIRED_FROM=$WB_FROM
  wexp "the retiredHeld line's droppedEvents after client $RB_PID's build, which set no hold" \
    "$(retired_step retiredHeld 0)" none
  wexp "the load's hold signalled after client $RB_PID's build, which set no hold" \
    "$(test -e "$CASE_DIR/load.go.held" && echo yes)" ""
  wb0 "LAKE_RESIDENT_HOLD_EXIT=$CASE_DIR/exit.go" --
  wexp "client $RB_PID: builder, against the process that the client with no hold started" "$BUILDER" "$starter"
  settle
  wait_watch_on
  decisions=$LAKE_RESIDENT_IDLE_LOG
  start=$(proc_start_time "$BUILDER") || fail "$CASE: process $BUILDER ended before its SIGTERM"
  resident_signal TERM "$BUILDER" "$start"
  poll 10 decided_by "$decisions" "$BUILDER" ||
    wfail "no exit decision of process $BUILDER within 10 s of its SIGTERM"
  sleep 1
  wexp "process $BUILDER, its exit logged and held (LAKE_RESIDENT_HOLD_EXIT of its last build), runs" \
    "$(proc_alive "$BUILDER" "$start" && echo yes)" yes
  touch "$CASE_DIR/exit.go"
  poll 10 not_running "$BUILDER" || wfail "process $BUILDER still ran 10 s after its exit's hold ended"
  wexp "the decisions of process $BUILDER in the idle log" \
    "$(jq -sc --argjson p "$BUILDER" 'map(select(.pid == $p) | .reason)' "$decisions")" '["sigterm"]'
}
# decided_by FILE PID: the idle log FILE holds an exit decision of process PID
decided_by() { jq -se --argjson p "$2" 'any(.[]; .pid == $p)' "$1" >/dev/null 2>&1; }

# ============================================================================================================
# Native outputs (natives: L with L.R, the root of `app`; N, built as static and shared libraries; the precompiled P;
# the extern library natc, whose function warns)
# ============================================================================================================

# A library's `.a` and `.so` and the executable removed by another process: each names the key that owns it, and the
# next build links them again, as a fresh Lake does.
case_nativeOutputRemoved() {
  enter natives
  warm --
  local f
  for f in .lake/build/lib/*N.a .lake/build/lib/*N.so .lake/build/bin/app; do
    test_exp -e "$f"
    rm "$f"
  done
  against_fresh --
  test_exp -e .lake/build/bin/app
  lw on - -
  wunit 'N:static' named
  wunit 'N:shared' named
  wunit 'app:exe' named
}

# A package with `nativeLibDir = "../lib"` and `leanLibDir` outside its build directory (remoteExec's N16 and N19):
# each output directory is covered, so the removal of the library's `.so` and a module's `.olean` there names its key.
case_outputDirOutside() {
  enter natives
  sed -i 's|^package natives$|package natives where\n  nativeLibDir := "../lib"\n  leanLibDir := "../olean"|' lakefile.lean
  export LAKE_WATCH_OUTPUT_DIRS=".lake/lib .lake/olean"
  warm --
  local so
  so=$(ls .lake/lib/*N.so | head -n 1)
  test_exp -n "$so"
  rm "$so" .lake/olean/N/A.olean
  against_fresh --
  test_exp -e "$so"
  test_exp -s .lake/olean/N/A.olean
  lw on - -
  wunit 'N:shared' named
  wmod N.A dirty named
}

# A whole build, then `lake build L --wfail`: R's link keys reach the extern library and are `target`, R's own unit is
# clean, and the build of L reaches only R's own keys, so the extern library (which warns) is not fetched.
case_partialLink() {
  enter natives
  warm --
  against_fresh -- L --wfail
  lw on - -
  wmod L.R reused
  no_match_text 'natives: the extern library natc' "$RB_OUT"
}

# `lake build +L.M:olean`, then the extern library's source changes, then `lake build +L.M:dynlib`, the first build
# to fetch that key: it runs as Lake runs it, the extern library builds again, and M's own keys are served.
case_linkAfterElab() {
  enter natives
  warm -- +L.M:olean
  put natc.c 'int natc_value(void) { return 2; }\n'
  against_fresh -- +L.M:dynlib
  lw on - -
  wmod L.M reused
}

# The C compiler's files change in place (a `cc` wrapper on PATH whose bytes change): a fallback, `watch: options`;
# the native keys build as a fresh Lake builds them. With `LEAN_CC=cc` Lake adds no flags of its own compiler, so the
# wrapper runs the compiler that Lake runs by default with the flags that Lake then adds (`LeanInstall.get`): the
# sysroot's `clang` with `Lean.Compiler.FFI`'s internal C flags to a compile (`-c`) and its internal linker flags to a
# link; else `$CC`, else `cc`.
case_ccChange() {
  enter natives
  local sysroot real flags cflags='' ldflags='' body
  sysroot=$("$LAKE" env printenv LEAN_SYSROOT)
  if [ -x "$sysroot/bin/clang" ]; then
    real=$sysroot/bin/clang
    cat > "$CASE_DIR/ccflags.lean" <<'EOF'
import Lean.Compiler.FFI
open Lean.Compiler.FFI

/-- The flags as words of `sh`, each quoted. -/
def words (flags : Array String) : String :=
  " ".intercalate (flags.toList.map fun f => "'" ++ f.replace "'" "'\\''" ++ "'")

def main (args : List String) : IO Unit := do
  let sysroot : System.FilePath := args.headD ""
  IO.println (words (getInternalCFlags sysroot))
  IO.println (words (getInternalLinkerFlags sysroot))
EOF
    flags=$("$LAKE" env lean --run "$CASE_DIR/ccflags.lean" "$sysroot") || fail "$CASE: no internal flags of $real"
    cflags=$(sed -n 1p <<<"$flags")
    ldflags=$(sed -n 2p <<<"$flags")
  else
    real=$(command -v "${CC:-cc}") || fail "$CASE: no C compiler ${CC:-cc}"
  fi
  echo "ccChange: the wrapper runs $real, with $cflags to a compile and $ldflags to a link"
  body=$(printf 'for a in "$@"; do [ "$a" != -c ] || exec %s "$@" %s; done\nexec %s "$@" %s' \
    "'$real'" "$cflags" "'$real'" "$ldflags")
  mkdir -p "$CASE_DIR/ccbin"
  printf '#!/bin/sh\n# 1\n%s\n' "$body" > "$CASE_DIR/ccbin/cc"
  chmod +x "$CASE_DIR/ccbin/cc"
  export PATH="$CASE_DIR/ccbin:$PATH" LEAN_CC=cc
  warm --
  printf '#!/bin/sh\n# 2\n%s\n' "$body" > "$CASE_DIR/ccbin/cc"
  against_fresh --
  lw options 0
}

# A package with `bootstrap = true` and a precompiled module: another process changes `lean.h` under its
# `buildDir/include/lean`: a fallback, `watch: options`.
case_bootstrapHeader() {
  enter natives
  sed -i 's|^package natives$|package natives where\n  bootstrap := true|' lakefile.lean
  local sysroot
  sysroot=$("$LAKE" env printenv LEAN_SYSROOT)
  mkdir -p .lake/build/include
  cp -r "$sysroot/include/lean" .lake/build/include/
  chmod -R u+w .lake/build/include
  warm -- P
  printf '\n/* residentWatch bootstrapHeader */\n' >> .lake/build/include/lean/lean.h
  against_fresh -- P
  lw options 0
}

# A build after a whole build, of each built-in facet's target: the captions, the job count, the warnings and the exit
# status equal a fresh Lake's, and `tableMismatch` is 0. The fixtures hold a precompiled library (P), a package
# `extern_lib` (natc), an executable with `supportInterpreter` (app), libraries with `needs` and with globs (Gen, Z),
# two packages (walkD), a failed library `extraDep` (Z's nz made to fail) and a failed `transImports` (Gen.G
# importing a missing module).
case_replayEqual() {
  local t facet
  enter natives
  sed -i 's|^  root := `L.R$|  root := `L.R\n  supportInterpreter := true|' lakefile.lean
  warm --
  # Each name is the CLI name of a built-in facet in Build/Facets.lean and Build/Infos.lean.
  local -a targets=(+L.M L N P @natives app natc)
  for facet in input lean header imports transImports precompileImports importInfo presetup setup depTrace depHash deps \
    leanArts elabArts irArts importArts importAllArts exportInfo metaExportInfo ltar olean olean.server olean.private \
    ilean ir.sig ir c bc c.o c.o.export c.o.noexport bc.o o o.export o.noexport linkInfoExport linkInfoNoExport dynlib; do
    targets+=("+L.M:$facet")
  done
  for facet in default modules elabArts irArts leanArts static static.export shared extraDep; do
    targets+=("L:$facet" "P:$facet")
  done
  for facet in deps transDeps defaultModules extraDep optCache cache optBarrel barrel optRelease release; do
    targets+=("@natives:$facet")
  done
  for facet in default exe; do targets+=("app:$facet"); done
  for facet in default static shared dynlib; do targets+=("natc:$facet"); done
  for t in "${targets[@]}"; do
    against_fresh -- "$t"
    wtable
  done
  restart_process
  CASE_SUB=needs enter_needs
  warm -- X Z Gen
  for t in X Z Gen Gen:modules +Gen.G +Gen.G:header +X:transImports @needs sourceFile sourceDir; do
    against_fresh -- "$t"
    wtable
  done
  sed -i 's|logWarning "needs: the target nz"|error "needs: the target nz fails"|' lakefile.lean
  put gen.txt 'NoSuchModule\n1\n'
  restart_process
  wb -- X Z
  wait_watch_on
  for t in Z +X:transImports X; do
    if [ "$t" = +X:transImports ]; then put Gen/G.lean 'import\n'; fi
    against_fresh -- "$t"
    test_exp "$RB_EXIT" != 0
    wtable
  done
  restart_process
  CASE_SUB=deps enter walkD
  warm -- M P/Duplicate
  for t in +M M P/PL P/Duplicate P/+M @walkD @P; do
    against_fresh -- "$t"
    wtable
  done
}

# ============================================================================================================
# Keys that are functions of the lakefile (needs: Gen needs `generate`, which writes Gen.G from gen.txt; X and X2
# import Gen.G; Y, Q plain; YP precompiled; Z needs nz, which warns; S needs sn; H needs readH; CP needs cpMark)
# ============================================================================================================

enter_needs() {
  enter needs
  mkdir -p Gen
}

# An input file of a `needs` target changes: the target is never kept and runs with Lake's checks; the modules that
# reach it are checked at every build (`target`), as a fresh Lake checks them; a module that does not reach it reuses.
case_nonModuleDep() {
  enter_needs
  warm -- X Y
  against_fresh -- X Y
  wmod Gen.G dirty target
  wmod X dirty target
  wreused Y
  put gen.txt '\n2\n'
  against_fresh -- X Y
  wmod Gen.G dirty target
  wreused Y
}

# A build of library Y after a whole build of Y and Z, where Z's `needs` target warns, with `--wfail`: Z's target does
# not run, and the build passes, as a fresh Lake's build of Y does.
case_partialNeeds() {
  enter_needs
  warm -- Y Z
  against_fresh -- Y --wfail
  no_match_text 'needs: the target nz' "$RB_OUT"
  wreused Y
}

# gen.txt and X are edited so that Gen.G gains `import Y`; `lake build X`: G is a seed (`target`), X is `named`.
case_generatorImporter() {
  enter_needs
  warm -- X
  put gen.txt 'Y\n1\n'
  put X.lean 'import Gen.G\n\ndef main : IO Unit := IO.println s!"needs {gValue} edited"\n'
  against_fresh -- X
  wmod Gen.G dirty target
  wmod X dirty named
}

# Q gains an import of Gen.G, whose library's `needs` input changed: G reaches its target, so it is checked at every
# build, as a fresh Lake does.
case_newImportNeeds() {
  enter_needs
  warm -- Q X
  put gen.txt '\n3\n'
  put Q.lean 'import Gen.G\n\ndef q : Nat := gValue\n'
  against_fresh -- Q X
  wmod Gen.G dirty target
  wmod Q dirty named
}

# The executable `app` whose root X, unedited, imports Gen.G; gen.txt makes G import Y, which X's imports did not
# reach; `lake build app`: X's transitive imports and the link equal a fresh Lake's; then the same with YP, a
# precompiled library.
case_importerLink() {
  enter_needs
  warm -- app
  put gen.txt 'Y\n1\n'
  against_fresh -- app
  wmod X dirty target
  # That build built X, so its own output writes name X at the next build (as in ownWrites), which only checks it.
  against_fresh -- app
  wmod X dirty named
  put gen.txt 'YP\n1\n'
  against_fresh -- app
  wmod X dirty target
}

# generatorImporter with the new import reaching the precompiled library YP: X's presetup waits for the generator
# before it fetches precompileImports, as Lake's order makes it.
case_generatorImporterPrecompiled() {
  enter_needs
  warm -- X
  put gen.txt 'YP\n1\n'
  put X.lean 'import Gen.G\n\ndef main : IO Unit := IO.println s!"needs {gValue} edited"\n'
  against_fresh -- X
  wmod X dirty named
}

# G imports Z, whose `needs` target nz warns; gen.txt drops `import Z`; `lake build X --wfail` passes, as a fresh
# Lake's does, since G's new run reaches Z no more.
case_dropImportNeeds() {
  enter_needs
  put gen.txt 'Z\n1\n'
  warm -- X
  put gen.txt '\n1\n'
  against_fresh -- X --wfail
  test_exp "$RB_EXIT" = 0
}

# Gen.G's `input` is not kept (its last run failed on a malformed import header), and gen.txt changed: G is a seed and
# runs as Lake runs it, the generator before the source.
case_inputAfterGenerator() {
  enter_needs
  warm -- X
  put Gen/G.lean 'import\n'
  against_fresh -- +Gen.G:input
  test_exp "$RB_EXIT" != 0
  put gen.txt '\n4\n'
  against_fresh -- X
  wmod Gen.G dirty target
}

# `readH`, which H needs, reads the header of H, and H's source changed: the build ends as a fresh Lake's.
case_needsReadsHeader() {
  enter_needs
  warm -- H
  put H.lean 'def h : Nat := 2\n'
  against_fresh -- H
  wmod H dirty named
}

# A whole build of S (S.G1, S.G2) with its `needs` target sn; sn.txt changes; `lake build +S.G1`, then `lake build S`:
# G1 and G2 are seeds at each build, and the last build checks G2 as a fresh Lake does.
case_staleCarry() {
  enter_needs
  warm -- S
  put sn.txt 'two\n'
  against_fresh -- +S.G1
  against_fresh -- S
  wmod S.G2 dirty target
}

# Two importers of Gen.G (X, X2) rebuilt at once after gen.txt changed, while Y, clean, runs its registration walk:
# the generator and G's olean run once, each kept job is registered once, and the job count equals a fresh Lake's.
case_createOnce() {
  enter_needs
  warm -- X X2 Y
  put gen.txt '\n5\n'
  against_fresh -- X X2 Y
  wreused Y
  test_exp "$(grep -c 'Gen.G' "$RB_OUT")" = "$(grep -c 'Gen.G' "$FRESH_OUT")"
}

# residentReuse's countProbe on CP, whose library needs cpMark (which writes a marker): warmed, then requested again,
# the marker is not written again, as a fresh countProbe does not write it; then cp.txt changes and a build of
# `+CP:olean` runs the generator before it reads the source, as a fresh Lake does.
case_countProbeNeeds() {
  enter_needs
  warm -- countProbe
  local marks
  marks=$(grep -c . "$CASE_DIR/cp.marker" 2>/dev/null || echo 0)
  against_fresh -- countProbe
  test_exp "$(grep -c . "$CASE_DIR/cp.marker" 2>/dev/null || echo 0)" = "$marks"
  put cp.txt 'two\n'
  against_fresh -- +CP:olean
  match_text 'import Y' CP.lean
  test_cmd cmp CP.lean "$FRESH_TREE/CP.lean"
  wmod CP dirty target
}

# A module (walkB's M2) whose import belongs to a library (L2, here precompiling its modules) whose `moreLinkLibs` holds
# a target of the lakefile (l2lib); M2's own library has no `needs`. M2's presetup fetches `L2:shared`, which fetches
# the target: M2 is `target`, checked by Lake at each build; then the target's input changes and M2's dynlib list and
# trace equal a fresh Lake's; M, which reaches no such key, reuses.
case_sharedReach() {
  enter walkB
  sed -i 's|^lean_lib L2 where$|lean_lib L2 where\n  precompileModules := true|' lakefile.lean
  warm -- +M +M2
  against_fresh -- +M +M2
  wmod M2 dirty target
  wreused M
  put l2c.c 'int l2c_value(void) { return 2; }\n'
  against_fresh -- +M +M2
  wmod M2 dirty target
  wreused M
}

# A dependency with `preferReleaseBuild` whose build directory is removed between two builds (as noRelease's): where
# the keeping build fetched the cache, the modules that reach that `extraDep` are `target`; the first build makes the
# dependency's build directory, which the watch's walk after it watches, and after its removal the build is a fallback,
# `watch: gap`; each build's job count and output equal a fresh Lake's.
case_buildCacheDep() {
  enter walkD
  wb0 --
  lw first 0
  wbranch 'P:extraDep' taken
  wait_watch_on
  against_fresh --
  lw on - -
  # A new process over existing outputs keeps quiet results. Fetching optCache in the same build in which
  # extraDep runs conservatively marks its branch taken, unlike the later probe in walkCacheProbe.
  restart_process
  wb0 -- +M @P:optCache
  wbranch 'P:extraDep' taken
  wait_watch_on
  against_fresh -- +M
  wmod M dirty target
  rm -rf P/.lake/build
  against_fresh --
  lw gap 0
}

# ============================================================================================================
# A custom target that writes a kept module's source or output around its fetches (targets)
# ============================================================================================================

# `lake build writeM`: the hook drains the watch before the walk of the first hit on T.M, finds its source named, and
# builds the new source, as a fresh Lake does.
case_targetWritesSource() {
  enter targets
  warm --
  against_fresh -- writeM
  wmod T.M dirty named
}

# `lake build writeAfterX`: X's hit walks to M first, so M keeps the result X's fetch gave, as a fresh Lake's job does.
case_targetWritesAfterReach() {
  enter targets
  warm --
  against_fresh -- writeAfterX
  wmod T.M reused
  against_fresh -- T
  wmod T.M dirty named
}

# `lake build removeOlean`: the header's hit reaches M's `header` and `input`; the drain before the hit on M's `olean`
# names M, so M's keys that this build has not reached run, and the `.olean` is restored or built, as a fresh Lake does.
case_targetPartialReach() {
  enter targets
  warm --
  against_fresh -- removeOlean
  test_exp -s "$(olean T.M)"
}

# A drain drops T.M's kept keys before they are reached, the build creates them again, a second drain names T.M, and
# +T.M:elabArts is fetched again: the created jobs stay in the store, so the build registers as many jobs as a fresh
# Lake's and runs T.M's keys as many times as a build with one drain (`redrainOnce`), where each runs once.
case_drainRecreated() { drain_recreated redrain; }
# drainRecreated with a second drain that is a fallback, which takes out every kept key that the build has not reached
case_drainRecreatedFallback() { drain_recreated redrainFallback; }
# drain_recreated TARGET: drainRecreated's steps, with TARGET as the build of the two drains
drain_recreated() {
  local once
  enter targets
  warm --
  against_fresh -- redrainOnce
  if resident_on; then
    wobj
    once=$(wkeys_run T.M)
    wexp "client $RB_PID: T.M's keysRun with one drain is above 0" "$(test "$once" -gt 0 2>/dev/null && echo yes)" yes
  fi
  # That build's own writes name T.M at the next build, which checks it; the one after starts with T.M clean
  against_fresh --
  against_fresh --
  wreused T.M
  against_fresh -- "$1"
  if resident_on; then
    wobj
    wexp "client $RB_PID: T.M's keysRun, against the build with one drain" "$(wkeys_run T.M)" "$once"
  fi
  test_exp -n "$(job_count "$RB_OUT")"
  test_exp "$(job_count "$RB_OUT")" = "$(job_count "$FRESH_OUT")"
}
# wkeys_run MODULE: the keysRun of MODULE in the build object that `wobj` read last, `none` where it lists no MODULE
wkeys_run() { wq "[.modules[]? | select(.module == \"$1\")] | .[0].keysRun // \"none\""; }
# job_count OUTPUT: the number of jobs in the success line of the build output in the file OUTPUT
job_count() { sed -n 's/^Build completed successfully (\([0-9]*\) jobs)\.$/\1/p' "$1"; }

# The same build of `rewriteMThenY` (a write that names T.M, then a hit on +T.Y:olean, which imports neither T.M nor
# T.X) in two processes: in `drained` the drain at that hit reads the write's event, before the build reaches T.M or T.X,
# which imports T.M; in `held` the drain is held over the build (LAKE_RESIDENT_WATCH_DRAIN_HOLD), so that no drain
# inside it reads the event and the next drain names T.M for the next build's start. The kept results must not depend on
# which drain read the event: the status's counts after the build and the next build's classes line, unit by unit, are
# the same in both, and in each that start finds T.X above T.M and runs its kept keys.
case_drainKeepsAbove() {
  local s
  local -A counts=() classes=()
  for s in drained held; do
    [ "$s" = drained ] || restart_process
    CASE_SUB=$s enter targets
    export LAKE_RESIDENT_WATCH_DRAIN_HOLD=$CASE_DIR/hold
    warm --
    if [ "$s" = held ]; then touch "$CASE_DIR/hold"; fi
    against_fresh -- rewriteMThenY
    settle
    rm -f "$CASE_DIR/hold"
    if resident_on; then
      rstatus
      counts[$s]=$(status_counts)
    fi
    against_fresh -- T
    wmod T.X dirty
    if resident_on; then
      classes[$s]=$(start_classes)
      wexp "client $RB_PID ($s): T.X is above at the start" "$(jq -r \
        'any(.[]?; (.key | endswith("/+T.X")) and (.classes | index("above") != null))' <<<"${classes[$s]}")" true
      wexp "client $RB_PID ($s): T.X's keysRun is above 0" \
        "$(test "$(wkeys_run T.X)" -gt 0 2>/dev/null && echo yes)" yes
    fi
  done
  unset LAKE_RESIDENT_WATCH_DRAIN_HOLD
  resident_on || return 0
  test_exp -n "${counts[drained]}"
  wexp "status's counts after the build, the drain inside it against the held drain" \
    "${counts[drained]}" "${counts[held]}"
  wexp "the next build's classes line, the drain inside the build against the held drain" \
    "${classes[drained]}" "${classes[held]}"
}

# ============================================================================================================
# How the keep walks the reach (walkA: WB precompiles its imports in a package with the extern library wext, WA
# imports WB; walkB; walkC: B imports T, whose library needs tn, A imports B; walkD: M imports PL of the dependency P)
# ============================================================================================================

case_walkRemovedUnit() {
  enter walkA
  local_build -- +WB +WA:imports
  wb0 -- +WB +WA:imports
  wait_watch_on
  wb0 -- +WA:header
  against_fresh -- +WA:header
  wmod WA dirty target
}

case_walkFailedUnit() {
  enter walkA
  local_build -- +WA:imports
  wb0 -- +WA:imports
  wait_watch_on
  put WB.lean 'import\n'
  wb -- +WB:header +WA:header
  test_exp "$RB_EXIT" != 0
  against_fresh -- +WA:header
  wmod WA dirty target
}

# The fresh Lake builds L before the process starts, so the process's build of L replays and writes nothing: a module
# that a build of the process compiled is named at the next build (ownWrites), and every unit above it, V among them,
# would then lose its kept keys, which no later build here reaches again.
case_walkFirstRun() {
  enter walkB
  local_build -- +V:transImports L
  wb0 -- +V:transImports
  wait_watch_on
  wb0 -- L
  wb0 -- +M2:transImports
  against_fresh -- +V:transImports
  wmod V dirty target
}

case_walkDroppedFill() {
  enter walkC
  local_build -- +B +A:imports
  wb0 -- +B +A:imports
  wait_watch_on
  put B.lean 'def b : Nat := 2\n'
  wb0 -- +A:header
  against_fresh -- +A:header
  wmod A reused
}

case_walkCacheProbe() {
  enter walkD
  mkdir -p P/.lake/build
  local_build -- +M
  wb0 -- +M
  wbranch 'P:extraDep' 'not taken'
  wait_watch_on
  wb -- @P:optCache
  wbranch 'P:extraDep' 'not taken'
  against_fresh -- +M
  wmod M reused
  rm -rf P/.lake/build
  against_fresh -- +M
  lw gap 0
}

# ============================================================================================================
# Modules whose result the kept data does not settle: symbolic links and hard links
# ============================================================================================================

# symlink_tree: W/C.lean a link to CASE_DIR/outside/C.lean, and W/Sub a link to the directory CASE_DIR/outside/Sub
# (W.Sub.D), both relative, so that a copy of the case's directory keeps them
symlink_tree() {
  mkdir -p "$CASE_DIR/outside/Sub"
  mv W/C.lean "$CASE_DIR/outside/C.lean"
  ln -s ../../outside/C.lean W/C.lean
  put "$CASE_DIR/outside/Sub/D.lean" 'def d : Nat := 1\n'
  ln -s ../../outside/Sub W/Sub
}

# A module whose source is a symbolic link is a seed of every build; an edit of the linked file is checked.
case_symlinkSource() {
  enter plain
  symlink_tree
  warm --
  steps_symlinkSource
}
# symlinkSource's steps after its warm build, which noDtypeWalk runs too
steps_symlinkSource() {
  against_fresh --
  wmod W.C dirty
  put "$CASE_DIR/outside/C.lean" 'def c : Nat := 4\n'
  against_fresh --
  wmod W.C dirty
}

# A module under a symbolically linked directory, and the module set whose glob walks it, are seeds of every build.
case_symlinkDir() {
  enter plain
  symlink_tree
  warm --
  steps_symlinkDir
}
# symlinkDir's steps after its warm build, which noDtypeWalk runs too
steps_symlinkDir() {
  against_fresh --
  wmod W.Sub.D dirty
  wunit 'W:modules' linked
  put "$CASE_DIR/outside/Sub/D.lean" 'def d : Nat := 2\n'
  against_fresh --
  wmod W.Sub.D dirty
}

# A change of a link's target, for a file and for a directory: an event on a link under a covered root, `unplaced`.
case_symlinkRetarget() {
  enter plain
  symlink_tree
  put "$CASE_DIR/outside/C2.lean" 'def c : Nat := 7\n'
  mkdir -p "$CASE_DIR/outside/Sub2"
  put "$CASE_DIR/outside/Sub2/D.lean" 'def d : Nat := 7\n'
  warm --
  ln -sfn ../../outside/C2.lean W/C.lean
  against_fresh --
  lw unplaced 0
  rm W/Sub
  ln -s ../../outside/Sub2 W/Sub
  against_fresh --
  lw unplaced 0
}

# A new `.lean` file inside the linked directory's target: the module set walks it, as a fresh Lake's does.
case_symlinkNewModule() {
  enter plain
  symlink_tree
  warm --
  put "$CASE_DIR/outside/Sub/N.lean" 'def n : Nat := 1\n'
  against_fresh --
  wmod W.Sub.N built
}

# A file link and a directory link in the package, outside `W/`, the one directory that library `W`'s glob (`W.*`)
# walks: no walked directory is a link, lies under one or holds one, so `W`'s `modules` key is not `linked`, and the next
# build reuses every module. `W` precompiles its modules and `Warn` imports `W.A`, so `Warn`'s build reaches
# `W:modules` through `W:shared` (`Module.fetchImportLibs`, `LeanLib.recBuildShared`): a `linked` key would check it.
case_symlinkOutsideGlob() {
  enter plain
  sed -i '/^name = "W"$/a precompileModules = true' lakefile.toml
  put Warn.lean 'import W.A\n\ntheorem warned : True := sorry\n'
  mkdir -p "$CASE_DIR/outside/docs"
  put "$CASE_DIR/outside/notes.md" 'notes\n'
  put "$CASE_DIR/outside/docs/guide.md" 'guide\n'
  ln -s ../outside/notes.md README.md
  ln -s ../outside/docs docs
  warm --
  against_fresh --
  wunit 'W:modules' clean
  wmod W.A reused
  wmod Warn reused
  lw on 5 0
}

# noDtypeWalk's newDirectory: a new directory W/New with a module in it, made after the keep below W (a subdirectory of
# the source root), and an importer of that module: the watch of W names W's `modules` key, and the drain adds W/New's
# watch and takes the module that it lists as created; the module set walks it and the importer builds, as a fresh
# Lake's do.
steps_newDirectory() {
  mkdir W/New
  put W/New/D.lean 'def d : Nat := 1\n'
  put Warn.lean 'import W.New.D\n\ntheorem warned : True := sorry\n'
  against_fresh --
  lw on 4 2
  wmod W.New.D built
  wmod Warn dirty named
  wunit 'W:modules' named
  wreused W W.A W.B W.C
}

# The watch's walk where the listing gives no entry's type: with LAKE_RESIDENT_WATCH_NO_DTYPE=1 the listing gives
# `DT_UNKNOWN` for every entry, so that the walk takes each entry's type from its `lstat`. The steps of symlinkSource,
# symlinkDir and newDirectory, each in a tree and a process of its own without the setting and with it, give the same
# watch log (each build's named paths and module outcomes, and the watches and recorded links of the build that set the
# watch up, less the trees' directories) and the same results (each build against a fresh Lake's). The build that set
# the watch up gives `walkLstats` equal to the entries of its watched directories with the setting, and 0 without it,
# where the listing gives each entry's type (as on the file systems of CI); those come last.
case_noDtypeWalk() {
  local s setting what first=1
  local -A digest=() lstats=() entries=()
  for s in symlinkSource symlinkDir newDirectory; do
    for setting in off on; do
      if [ "$first" = 0 ]; then restart_process; fi
      first=0
      if [ "$setting" = on ]; then export LAKE_RESIDENT_WATCH_NO_DTYPE=1; else unset LAKE_RESIDENT_WATCH_NO_DTYPE; fi
      CASE_SUB=$s-$setting enter plain
      if [ "$s" != newDirectory ]; then symlink_tree; fi
      # With sources at least 2 s old (`maySourceStamp`), the fresh warm build writes source.stamps before the walk
      sleep 3
      warm --
      walk_count
      lstats[$s-$setting]=$WALK_LSTATS entries[$s-$setting]=$WALK_ENTRIES
      "steps_$s"
      digest[$s-$setting]=$(walk_digest)
    done
    unset LAKE_RESIDENT_WATCH_NO_DTYPE
    if [ "${digest[$s-on]}" != "${digest[$s-off]}" ]; then
      echo "--- $s: the watch log without LAKE_RESIDENT_WATCH_NO_DTYPE (<), with it (>)"
      diff <(printf '%s\n' "${digest[$s-off]}") <(printf '%s\n' "${digest[$s-on]}") || true
      wfail "$s: the watch log differs with LAKE_RESIDENT_WATCH_NO_DTYPE=1"
    fi
    wexp "$s: walkLstats with LAKE_RESIDENT_WATCH_NO_DTYPE=1, against the entries of its watched directories" \
      "${lstats[$s-on]}" "${entries[$s-on]}"
  done
  for s in symlinkSource symlinkDir newDirectory; do
    what="$s: walkLstats without LAKE_RESIDENT_WATCH_NO_DTYPE (its watched directories hold ${entries[$s-off]} entries)"
    wexp "$what" "${lstats[$s-off]}" 0
  done
}

# The walk's typed listing (`Lake.Resident.readDirTyped`): a directory with a regular
# file, a subdirectory, a file link, a directory link and a FIFO, listed by the binding (Listing.lean) and by `lstat`
# (the shell's file tests over a glob of the directory; uutils' `find` leaves the FIFO out of its
# `-printf` listing): each name once, no `.` or `..`, and each type the `lstat` type or `DT_UNKNOWN` (0). The binding's C
# text has no IR that the interpreter runs, so Listing.lean runs in `lean` with Lake's shared library loaded
# (`--load-dynlib`), where the interpreter finds its compiled code; a program linked with -lLake_shared would take
# BUILD_DIR's library, which can be the toolchain's, not that of the Lake under test.
case_listingTypes() {
  local dir out lib errno rc=0 t name p
  local -A want=() seen=()
  CASE_DIR=$WORK/$CASE
  dir=$CASE_DIR/listing out=$CASE_DIR/listing.out
  mkdir -p "$dir/sub"
  put "$dir/file" 'file\n'
  ln -s file "$dir/file-link"
  ln -s sub "$dir/dir-link"
  mkfifo "$dir/fifo"
  lib=$(lake_shared_lib)
  [ -f "$lib" ] || fail "$CASE: Lake's shared library $lib does not exist"
  echo "\$ (cd $CASE_DIR && $LAKE env lean --load-dynlib=$lib --run Listing.lean $dir)"
  (cd "$CASE_DIR" && exec "$LAKE" env lean --load-dynlib="$lib" --run "$RESIDENT_TEST_DIR/Listing.lean" "$dir") \
    > "$out" 2>&1 || rc=$?
  cat "$out"
  [ "$rc" = 0 ] || fail "$CASE: Listing.lean exited $rc"
  # `-L` first: the other tests follow a link
  shopt -s dotglob nullglob
  for p in "$dir"/*; do
    if [ -L "$p" ]; then t=10
    elif [ -d "$p" ]; then t=4
    elif [ -p "$p" ]; then t=1
    elif [ -S "$p" ]; then t=12
    elif [ -c "$p" ]; then t=2
    elif [ -b "$p" ]; then t=6
    elif [ -f "$p" ]; then t=8
    else fail "$CASE: no file test gives the type of $p"
    fi
    want[${p##*/}]=$t
  done
  shopt -u dotglob nullglob
  errno=$(sed -n 's/^errno //p' "$out")
  [ "$errno" = 0 ] || fail "$CASE: the listing's errno is '$errno'"
  while read -r _ t name; do
    case $name in ''|.|..) fail "$CASE: the listing gives the name '$name'" ;; esac
    [ -z "${seen[$name]:-}" ] || fail "$CASE: the listing gives $name twice"
    seen[$name]=1
    [ -n "${want[$name]:-}" ] || fail "$CASE: the listing gives $name, which lstat does not find"
    [ "$t" = "${want[$name]}" ] || [ "$t" = 0 ] || fail "$CASE: $name: the listing's type $t, lstat's ${want[$name]}"
  done < <(grep '^entry ' "$out")
  for name in "${!want[@]}"; do [ -n "${seen[$name]:-}" ] || fail "$CASE: the listing lacks $name"; done
}

# The walk's merge where two covered roots reach one directory by two paths: the source root
# `lnk/lib/lean` of a library `Alias`, with `lnk` a link to `.lake/build` (`inotify_add_watch` follows a link in an
# earlier component), and the build directory, which comes after the source roots in `coveredRoots`. The shared
# descriptors are mapped as the build directory's: the watches of the walk after the first build (its `published` line)
# are the serial walk's (fixtures/aliasedRoots-watches.txt, recorded by this case), the kernel's watches of the
# process's inotify descriptor are its `watchCount`, and W.A's `.olean` removed there names W.A, which the next build
# restores as a fresh Lake does.
case_aliasedRoots() {
  local got fd link n fds=() links=()
  enter plain
  printf '\n[[lean_lib]]\nname = "Alias"\nsrcDir = "lnk/lib/lean"\n' >> lakefile.toml
  ln -s .lake/build lnk
  warm --
  if resident_on; then
    wpub
    got=$(jq -r --arg d "$CASE_DIR/" --arg r "$(realpath "$CASE_DIR")/" '
      def rel: if startswith($r) then .[($r | length):] elif startswith($d) then .[($d | length):] else . end;
      .watches[]? | "\(.path | rel) \(.source)"' <<<"$WPUB")
    if ! diff "$RESIDENT_TEST_DIR/fixtures/aliasedRoots-watches.txt" <(printf '%s\n' "$got"); then
      echo "--- the walk's watches"
      printf '%s\n' "$got"
      wfail "the walk's watches differ from fixtures/aliasedRoots-watches.txt"
    fi
    # The inotify descriptor's link: `anon_inode:inotify` on Linux, `anon_inode:[inotifyfd:<n>]` under gVisor
    for fd in /proc/"$BUILDER"/fd/*; do
      link=$(readlink "$fd") || continue
      case $link in anon_inode:inotify|'anon_inode:[inotifyfd:'*) fds+=("${fd##*/}") links+=("$link") ;; esac
    done
    wexp "the process's inotify descriptors" "${#fds[@]}" 1
    if [ ${#fds[@]} = 1 ]; then
      n=$(grep -c '^inotify wd:' "/proc/$BUILDER/fdinfo/${fds[0]}" || true)
      if [ "${links[0]}" = anon_inode:inotify ] || [ "${n:-0}" != 0 ]; then
        echo "aliasedRoots: the kernel's watches ${n:-0}, watchCount $(jq -r .watchCount <<<"$WPUB")"
        wexp "the kernel's watches of the process's inotify descriptor" "${n:-0}" "$(jq -r .watchCount <<<"$WPUB")"
      else
        echo "SKIP: aliasedRoots: the fdinfo of the process's inotify descriptor (${links[0]}) gives no" \
          "\`inotify wd:\` lines (gVisor)"
      fi
    fi
  fi
  rm "$(olean W.A)"
  against_fresh --
  test_exp -s "$(olean W.A)"
  lw on - -
  wmod W.A dirty named
  wnamed "$(olean W.A)" watch
  wreused W.C Warn
}

# A source with a second hard link outside the covered directories, edited through that link: its kept link count is
# above 1, so it is a seed (`linked`), checked as a fresh Lake does.
case_hardLinkSource() {
  enter plain
  mkdir -p "$CASE_DIR/outside"
  ln W/A.lean "$CASE_DIR/outside/A.lean"
  warm --
  against_fresh --
  wmod W.A dirty linked
  put "$CASE_DIR/outside/A.lean" 'def a : Nat := 2\n'
  against_fresh --
  wmod W.A dirty linked
}

# After a no-change build, another process links a kept source from an unwatched directory and edits it through the
# link: no event; the `lstat` of each kept source at the build's start names the module (`by: stat`); in a second
# step the link is removed before the next build.
case_hardLinkLater() {
  enter plain
  mkdir -p "$CASE_DIR/outside"
  warm --
  wb0 --
  ln W/A.lean "$CASE_DIR/outside/A.lean"
  put "$CASE_DIR/outside/A.lean" 'def a : Nat := 2\n'
  against_fresh --
  wmod W.A dirty
  wnamed "$TREE/W/A.lean" stat
  rm "$CASE_DIR/outside/A.lean"
  wb0 --
  wb0 --
  ln W/A.lean "$CASE_DIR/outside/A.lean"
  put "$CASE_DIR/outside/A.lean" 'def a : Nat := 3\n'
  rm "$CASE_DIR/outside/A.lean"
  against_fresh --
  wmod W.A dirty
  wnamed "$TREE/W/A.lean" stat
}

# hard_linked_output FILE: FILE gets another link in CASE_DIR/outside before the keeping build, then is changed in
# place through it; the next build checks its key (`linked`) as a fresh Lake does
hard_linked_output() {
  mkdir -p "$CASE_DIR/outside"
  ln "$1" "$CASE_DIR/outside/$(basename "$1")"
  restart_process
  wb0 --
  wait_watch_on
  append_byte "$CASE_DIR/outside/$(basename "$1")"
  against_fresh --
}

# The artifact cache on: a module's `.olean` with a third link (its cache entry is the second).
case_hardLinkOutput() {
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  enter plain
  warm --
  hard_linked_output "$(olean W.A)"
  wmod W.A dirty linked
}

# A module's `.trace` with a second link, changed in place.
case_hardLinkTrace() {
  enter plain
  warm --
  mkdir -p "$CASE_DIR/outside"
  ln .lake/build/lib/lean/W/A.trace "$CASE_DIR/outside/A.trace"
  restart_process
  wb0 --
  wait_watch_on
  printf '\n' > "$CASE_DIR/outside/A.trace"
  against_fresh --
  wmod W.A dirty linked
}

# An executable's `.trace` with a second link, changed in place.
case_hardLinkExeTrace() {
  enter plain
  printf '\n[[lean_exe]]\nname = "app"\nroot = "Main"\n' >> lakefile.toml
  put Main.lean 'import W.A\n/-! Executable with no lakefile-function dependency. -/\ndef main : IO Unit := IO.println a\n'
  local_build -- app
  mkdir -p "$CASE_DIR/outside"
  ln .lake/build/bin/app.trace "$CASE_DIR/outside/app.trace"
  wb0 -- app
  wait_watch_on
  printf '\n' > "$CASE_DIR/outside/app.trace"
  against_fresh -- app
  wunit 'app:exe' linked
}

# An `.olean` with a second link in a package that does not write the artifact cache, where Lake makes one.
case_hardLinkOutputNoCache() {
  enter plain
  warm --
  hard_linked_output "$(olean W.A)"
  wmod W.A dirty linked
}

# The artifact cache on: with no process running, W.A's cache entry is replaced by a copy (its mapping kept) and its
# `.olean` gets a second link outside, so that the `.olean` has two links and is not its entry. Its outputs stamp still
# matches, so a new process's build reuses W.A without comparing the `.olean` with its entry; a change in place through
# the outside link makes the next build check W.A (`linked`), as a fresh Lake, whose stamp no longer matches, does.
case_outputLinkNotEntry() {
  local olean entry
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  enter plain
  warm --
  restart_process
  olean=$(olean W.A)
  entry=$LAKE_CACHE_DIR/artifacts/$(cat "$olean.hash").olean
  test_exp "$(stat -c %i "$entry")" = "$(stat -c %i "$olean")"
  cp -p "$entry" "$entry.copy"
  mv "$entry.copy" "$entry"
  mkdir -p "$CASE_DIR/outside"
  ln "$olean" "$CASE_DIR/outside/A.olean"
  wb0 --
  wait_watch_on
  append_byte "$CASE_DIR/outside/A.olean"
  against_fresh --first 'wmod W.A dirty linked' --
}

# A library's `.a` and `.so`, each with a second link made before the keep: their keys are `linked`.
case_hardLinkLib() {
  enter plain
  local_build -- W:static W:shared
  mkdir -p "$CASE_DIR/outside"
  local f
  for f in .lake/build/lib/*W.a .lake/build/lib/*W.so; do ln "$f" "$CASE_DIR/outside/"; done
  wb0 -- W:static W:shared
  wait_watch_on
  against_fresh -- W:static W:shared
  wunit 'W:static' linked
  wunit 'W:shared' linked
}

# ============================================================================================================
# The link record of two trees on one Lake cache (the artifact cache on)
# ============================================================================================================

# The second tree restores the same outputs from the cache with Lake before the first tree's process starts: its
# record names its links, so no key is `linked`, and every module reuses.
case_linkRecordShared() {
  enter plain
  shared_trees
  wb0 --
  lw first 0
  wait_watch_on
  against_fresh --
  lw on 5 0 0
  if resident_on; then wobj; wexp "keep.linked" "$(wq '.keep.linked')" 0; fi
}

# `cp -al` of the first tree's `.lake` into a second tree, a Lake build there (which links nothing), then a keep of the
# first tree's results made after the copy (the keep counts the links at the build that kept a key; a copy made after
# that build is a writer that no event shows), then a change in place of an `.olean` through the copy: no record names
# the copy's links, so the key is `linked` and checked at each build.
case_cpAlCopy() {
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  enter plain
  warm --
  copy_fixture "$CASE_DIR/second" plain
  cp -al .lake "$CASE_DIR/second/.lake"
  in_second local_build --
  restart_process
  wb0 --
  wait_watch_on
  append_byte "$(olean W.A "$CASE_DIR/second")"
  against_fresh --
  wmod W.A dirty linked
}

# A recorded path removed (with another unrecorded link to its file), another replaced by a different file (with an
# unrecorded link to the old one), and a shared file whose mode another process changed after the last recorded link:
# none counts, and the keys are `linked`.
case_linkRecordStale() {
  enter plain
  shared_trees
  local second=$CASE_DIR/second
  mkdir -p "$CASE_DIR/outside"
  rm "$(olean W.A "$second")"
  ln "$(olean W.A)" "$CASE_DIR/outside/A.olean"
  cp "$(olean W.B "$second")" "$CASE_DIR/B.olean.copy"
  ln "$(olean W.B)" "$CASE_DIR/outside/B.olean"
  mv "$CASE_DIR/B.olean.copy" "$(olean W.B "$second")"
  chmod a-w "$(olean W.C "$second")"
  wb0 --
  wait_watch_on
  against_fresh --
  wmod W.A dirty linked
  wmod W.B dirty linked
  wmod W.C dirty linked
}

# A recorded path removed and made again as a hard link to the same file: in its old directory; then followed by a
# Lake restore of the same file into a third tree that records a later link; then by a Lake build in the second tree
# that builds another module in the same directory and flushes; and after its directory was removed and made again
# (`rm -rf .lake`, then `cp -al`): none counts, and W.A is `linked`. Each act comes after the build that kept W.A, so
# the process starts again before each check: its keep reads the links at the build that keeps W.A.
case_linkRecordRevived() {
  enter plain
  shared_trees
  local second=$CASE_DIR/second
  wb0 --
  rm "$(olean W.A "$second")"
  ln "$(olean W.A)" "$(olean W.A "$second")"
  restart_process
  wb0 --
  wait_watch_on
  against_fresh --
  wmod W.A dirty linked
  copy_fixture "$CASE_DIR/third" plain
  (cd "$CASE_DIR/third" && local_build --)
  restart_process
  wb0 --
  wait_watch_on
  against_fresh --
  wmod W.A dirty linked
  put "$second/W/C.lean" 'def c : Nat := 6\n'
  in_second local_build --
  restart_process
  wb0 --
  wait_watch_on
  against_fresh --
  wmod W.A dirty linked
  rm -rf "$second/.lake"
  cp -al .lake "$second/.lake"
  restart_process
  wb0 --
  wait_watch_on
  against_fresh --
  wmod W.A dirty linked
}

# A record whose last line is cut part way, and then a record of another `v`: neither counts. The second change comes
# after the build that kept the keys, so the process starts again and keeps them before the check.
case_linkRecordTorn() {
  enter plain
  shared_trees
  local rec=$LAKE_CACHE_DIR/links/$SECOND_KEY.jsonl last module
  if ! have_record "$rec"; then return 0; fi
  last=$(tail -n 1 "$rec" | jq -r '.p')
  module=$(sed -E -e 's#.*/\.lake/build/(lib/lean|ir)/##' -e 's|\.[a-z.]+$||' -e 's|/|.|g' <<<"$last")
  echo "the record's last name: $last (module $module)"
  truncate -s -5 "$rec"
  wb0 --
  wait_watch_on
  against_fresh --
  wmod "$module" dirty linked
  sed -i '1s/"v":1/"v":2/' "$rec"
  restart_process
  wb0 --
  wait_watch_on
  against_fresh --
  lw on 0 -
}

# A second tree that a Lake without the link record built (no record): the shared keys are `linked` at each build;
# then that tree removes its build directory and restores it with this Lake, and its record names its links.
case_linkRecordOlder() {
  enter plain
  shared_trees
  rm -f "$LAKE_CACHE_DIR/links/$SECOND_KEY".*
  wb0 --
  wait_watch_on
  against_fresh --
  lw on 0 -
  rm -rf "$CASE_DIR/second/.lake/build"
  in_second local_build --
  wb0 --
  against_fresh --
  lw on 5 0
}

# inflate FILE: appends copies of FILE's lines after its header until it is larger than 1 MiB, so that the next flush
# rewrites it
inflate() {
  local body size n i LC_ALL=C
  have_record "$1" || return 0
  body=$(tail -n +2 "$1")
  [ -n "$body" ] || { wfail "the record $1 names nothing"; return 0; }
  size=$(fsize "$1")
  # The fewest copies of the body (and its newline) that take the file past 1 MiB + 4 KiB, appended in one write
  n=0
  if [ "$size" -le $((1024 * 1024 + 4096)) ]; then n=$(( (1024 * 1024 + 4096 - size) / (${#body} + 1) + 1 )); fi
  for ((i = 0; i < n; i++)); do printf '%s\n' "$body"; done >> "$1"
}

# Flushes of two trees' Lakes at once, and a flush that finds its record larger than twice its header's `size`: each
# record parses whole, and the rewritten one names each path once.
case_linkRecordRewrite() {
  enter plain
  shared_trees
  local rec=$LAKE_CACHE_DIR/links/$SECOND_KEY.jsonl dirs=$LAKE_CACHE_DIR/links/$SECOND_KEY.dirs.jsonl
  inflate "$rec"
  inflate "$dirs"
  local before one two
  before=$(fsize "$rec")
  rm "$(olean W.A)" "$(olean W.B "$CASE_DIR/second")"
  # The two trees' fresh Lakes at once, each restoring an output and flushing its own record
  (exec env LAKE_RESIDENT=0 "$LAKE" --dir "$CASE_DIR/second" build > "$CASE_DIR/second.out" 2>&1) &
  two=$!
  track_bg "$two"
  start_build LAKE_RESIDENT=0 --
  one=$RB_PID
  collect "$one"
  cat "$RB_OUT"
  want_exit 0
  expect_local "$one" off
  wait "$two" || { cat "$CASE_DIR/second.out"; fail "$CASE: the second tree's build failed"; }
  expect_local "$two" off
  local f
  for f in "$LAKE_CACHE_DIR"/links/*.jsonl; do
    if [ -e "$f" ]; then test_cmd jq -c . "$f" > /dev/null; fi
  done
  if [ -f "$rec" ]; then
    [ "$(fsize "$rec")" -lt "$before" ] || wfail "the second tree's record was not rewritten ($(fsize "$rec") bytes)"
    wexp "paths named twice in the rewritten record" \
      "$(tail -n +2 "$rec" | jq -r '.p' | sort | uniq -d | wc -l)" 0
  fi
}

# cache_service: the mock cache server of ../cacheTransfer (bearer tokens, one store), started as ../remoteCache/lib.sh
# starts it, and the settings with which a tree's builds queue their outputs and `lake cache push` uploads them
# (LAKE_CONFIG with the service `bearer`, the write-back queue on, claims off, as remoteCachePush's `on_a`); and
# INTERPOSE, remoteCachePush's interposer (Interpose.c), which pauses a push where it takes a cache entry away
cache_service() {
  local dir=$CASE_DIR/service url
  mkdir -p "$dir"
  echo test-token-1 > "$dir/tokens"
  "$PYTHON" "$RESIDENT_TEST_DIR/../cacheTransfer/server.py" --store "$dir/store" --port-file "$dir/port" \
    --tokens "$dir/tokens" >> "$dir/server.log" 2>&1 &
  track_bg "$!"
  poll 30 test -s "$dir/port" || { cat "$dir/server.log"; fail "$CASE: the mock cache server did not start"; }
  url=http://127.0.0.1:$(cat "$dir/port")
  printf '[[cache.service]]\nname = "bearer"\ntype = "s3"\nartifactEndpoint = "%s/bearer/a0"\nrevisionEndpoint = "%s/bearer/r0"\n' \
    "$url" "$url" > "$dir/services.toml"
  export LAKE_CONFIG=$dir/services.toml RESERVOIR_API_URL=$url/ok/api/v1 LAKE_REMOTE_CACHE=bearer \
    LAKE_CACHE_TOKEN_CMD='echo test-token-1' LAKE_REMOTE_CACHE_QUEUE=true LAKE_REMOTE_CACHE_CLAIMS=false ELAN_TOOLCHAIN=
  INTERPOSE=$CASE_DIR/interpose.so
  test_cmd cc -shared -fPIC -o "$INTERPOSE" "$RESIDENT_TEST_DIR/../remoteCachePush/Interpose.c" -ldl
}

# On one record, a second writer waits for the lock while the first writer rewrites it: the waiting writer's line is in
# the record that the rewrite renamed into place. The second writer is a real `lake cache push` that links (the return
# of a captured entry whose bytes are right, CLI/CachePush.lean:292, reached as remoteCachePush's
# `case_push_repair_race` reaches it): the tree's W.A entry is made wrong through its link, the push is paused where it
# takes the entry away, the entry is repaired, and the push takes the right bytes and links them back. RewriteHold.c
# pauses the first writer before the rewritten record's rename, while it holds the lock. While held, the test releases
# the push, waits until its return link has happened, and checks that its flush has not appeared in that record.
case_linkRecordWaiter() {
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  enter plain
  cache_service
  git init -q && git -c user.name=test -c user.email=test@example.com add -A &&
    git -c user.name=test -c user.email=test@example.com commit -qm fixture
  local_build --
  local key rec lock entry push writer before recorded=1
  key=$(rkey "$TREE")
  rec=$LAKE_CACHE_DIR/links/$key.jsonl
  lock=$LAKE_CACHE_DIR/links/$key.lock
  inflate "$rec"
  inflate "$LAKE_CACHE_DIR/links/$key.dirs.jsonl"
  have_record "$rec" || recorded=0
  entry=$(find "$LAKE_CACHE_DIR/artifacts" -type f -samefile "$(olean W.A)" | head -n 1)
  [ -n "$entry" ] || fail "$CASE: W.A's .olean has no cache entry"
  cp "$entry" "$CASE_DIR/good-entry"
  test_cmd "$PYTHON" "$RESIDENT_TEST_DIR/../remoteCachePush/push_check.py" flip "$(olean W.A)"
  local rewrite=$CASE_DIR/rewrite.so
  test_cmd cc -shared -fPIC -o "$rewrite" "$RESIDENT_TEST_DIR/RewriteHold.c" -ldl
  # latest_f: the newest flush that the record gives for the cache entry's own name, 0 where it gives none
  latest_f() { jq -s --arg p "$entry" '[.[] | select(.p? == $p) | .f] | max // 0' "$rec"; }
  before=$(if [ -f "$rec" ]; then latest_f; else echo 0; fi)
  rm -f "$CASE_DIR/entry-ready" "$CASE_DIR/entry-release" "$CASE_DIR/push-linked" "$CASE_DIR/rewrite-ready"
  mkfifo "$CASE_DIR/rewrite-gate"
  (PROBE_ENTRY_READY=$CASE_DIR/entry-ready PROBE_ENTRY_RELEASE=$CASE_DIR/entry-release LD_PRELOAD="$INTERPOSE:$rewrite" \
    WATCH_PUSH_ENTRY=$entry WATCH_PUSH_LINKED=$CASE_DIR/push-linked \
    "$LAKE" --dir "$TREE" cache push > "$CASE_DIR/push.out" 2>&1) &
  push=$!
  track_bg "$push"
  wait_file "$CASE_DIR/entry-ready" 120 || { cat "$CASE_DIR/push.out"; fail "$CASE: the push did not pause"; }
  rm -f "$entry"
  cp "$CASE_DIR/good-entry" "$entry"
  # Keep the first writer's compiler inputs valid while the push holds the replacement race.
  cp "$CASE_DIR/good-entry" "$(olean W.A)"
  rm "$(olean W.B)"
  (exec env LAKE_RESIDENT=0 LD_PRELOAD="$rewrite" WATCH_REWRITE="$rec" WATCH_REWRITE_READY="$CASE_DIR/rewrite-ready" \
    WATCH_REWRITE_GATE="$CASE_DIR/rewrite-gate" "$LAKE" --dir "$TREE" build > "$CASE_DIR/writer.out" 2>&1) &
  writer=$!
  track_bg "$writer"
  if [ "$recorded" = 1 ]; then
    wait_file "$CASE_DIR/rewrite-ready" 120 || { cat "$CASE_DIR/writer.out"; fail "$CASE: rewrite did not reach its rename"; }
    lock_held "$lock" || fail "$CASE: the paused rewrite holds no record lock"
    wexp "duplicate paths in the pending rewrite" \
      "$(jq -r '.p // empty' "$(cat "$CASE_DIR/rewrite-ready")" | sort | uniq -d | wc -l)" 0
  fi
  touch "$CASE_DIR/entry-release"
  wait_file "$CASE_DIR/push-linked" 120 || { cat "$CASE_DIR/push.out"; fail "$CASE: the push did not link its captured entry back"; }
  if [ "$recorded" = 1 ]; then
    wexp "push's latest flush while rewrite is held" \
      "$(latest_f)" "$before"
    kill -0 "$push" 2>/dev/null || wfail "the push ended while the record rewrite still held its lock"
    printf x > "$CASE_DIR/rewrite-gate"
  fi
  wait "$writer" || { cat "$CASE_DIR/writer.out"; fail "$CASE: the tree's build failed"; }
  expect_local "$writer" off
  wait "$push" || { cat "$CASE_DIR/push.out"; fail "$CASE: lake cache push failed"; }
  cat "$CASE_DIR/push.out"
  test_cmd cmp "$entry" "$CASE_DIR/good-entry"
  if have_record "$rec"; then
    test_cmd jq -c . "$rec" > /dev/null
    local after
    after=$(latest_f)
    [ "$after" -gt "$before" ] || wfail "the push's return link has no later flush in the rewritten record"
    [ "$(jq -r '.p // empty' "$rec" | grep -cxF "$(olean W.B)" || true)" -ge 1 ] ||
      wfail "the rewritten record lost the build's restored output"
  fi
}

# A tree builds an output and caches it (two links: the record names the output's own name), and a second tree
# restores it; and a file with a second name (`cp -al`) before Lake links it into the cache (three links: its own
# name is not recorded): the second tree's keep does not mark the first case's key, and marks the second's.
case_linkRecordSource() {
  enter plain
  mkdir -p "$CASE_DIR/outside"
  # Each output has one name; W.C's `.olean` gets a second before Lake links the outputs into the cache
  local_build --
  ln "$(olean W.C)" "$CASE_DIR/outside/C.olean"
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  local_build --
  mkdir -p "$CASE_DIR/second"
  cp -a W W.lean Warn.lean lakefile.toml "$CASE_DIR/second/"
  cd "$CASE_DIR/second"
  TREE=$CASE_DIR/second
  local_build --
  wb0 --
  wait_watch_on
  against_fresh --
  wmod W.A reused
  wmod W.C dirty linked
}

# carry_trees: shared_trees of the carry package (a Lean lakefile with the target `scribble`), then the first tree's
# process with its first build and, once the watch is `on`, a second
carry_trees() {
  enter plain carry
  shared_trees plain carry
  wb0 --
  wait_watch_on
  wb0 --
}
# carry_check [MODULE=OUTCOME ...]: the first tree's process stopped and started again, two builds (the second once the
# watch is `on`), and the second's outcome of each MODULE (`reused`, or a reason: checked or built with that first
# reason)
carry_check() {
  local p
  restart_process
  wb0 --
  wait_watch_on
  against_fresh --
  for p in "$@"; do
    case ${p#*=} in
      named | target | linked | service | above) wmod "${p%%=*}" dirty "${p#*=}" ;;
      *) wmod "${p%%=*}" "${p#*=}" ;;
    esac
  done
}
# candidate_line PATH: the watch log's last candidate line of PATH (a first-tree file whose links the keep read), or
# nothing
candidate_line() {
  jq -c --arg p "$1" 'select(.kind == "candidate" and .path == $p)' "$LAKE_RESIDENT_WATCH_LOG" 2>/dev/null | tail -n 1
}
# wcounted PATH true|false: PATH's last candidate line has a counted name (true) or none (false)
wcounted() {
  resident_on || return 0
  local line
  line=$(candidate_line "$1") || line=''
  [ -n "$line" ] || { wfail "no candidate line of $1"; return 0; }
  wexp "a counted name of $1" "$(jq -r '[.names[]? | select(.counted)] | length > 0' <<<"$line")" "$2"
}
# stamp_k WHAT BEFORE AFTER carried|own: AFTER (`<f> <k>`, a directory's latest stamp line after a build) is a line
# after BEFORE (`<f> <k>`), whose `k` is BEFORE's (`carried`: the build's check found the directory as BEFORE gives it)
# or its own `f` (`own`)
stamp_k() {
  local f0 k0 f1 k1
  if [ "$2" = none ] || [ "$3" = none ]; then rfail "$1: no stamp line before ($2) or after ($3) the build"; return 0; fi
  read -r f0 k0 <<<"$2"
  read -r f1 k1 <<<"$3"
  [ "$f1" -gt "$f0" ] || rfail "$1: the build wrote no stamp line (latest f $f1, before $f0)"
  if [ "$4" = carried ]; then rexp "$1: k of the build's stamp line" "$k1" "$k0"
  else rexp "$1: k of the build's stamp line" "$k1" "$f1"; fi
}
# carry_expect WHAT FILE FROM CHECK TRIGGER [CARRYNS]: the LAKE_LINK_CARRY_LOG FILE gained one line past byte FROM, with
# `check` CHECK, `trigger` TRIGGER (`null` for none) and, where given, `carryNs` CARRYNS
carry_expect() {
  local lines n
  lines=$(tail -c +$(($3 + 1)) "$2" 2>/dev/null) || lines=''
  n=$(grep -c . <<<"$lines" || true)
  if [ "$n" != 1 ]; then rfail "$1: LAKE_LINK_CARRY_LOG gained $n lines, not one (want check $4, trigger $5)"; return 0; fi
  rexp "$1: LAKE_LINK_CARRY_LOG check" "$(jq -r '.check' <<<"$lines" 2>/dev/null)" "$4"
  rexp "$1: LAKE_LINK_CARRY_LOG trigger" "$(jq -r '.trigger' <<<"$lines" 2>/dev/null)" "$5"
  if [ -n "${6:-}" ]; then rexp "$1: LAKE_LINK_CARRY_LOG carryNs" "$(jq -r '.carryNs' <<<"$lines" 2>/dev/null)" "$6"; fi
}

# The second tree edits W.C, whose output directory holds W.A's and W.B's outputs too, and Lake builds it there: the
# rebuild's check finds the directory as its latest stamp line gives it, so its stamp line carries that line's `k`,
# and the first tree's keep counts the unchanged modules' names under that line: W.A and W.B reuse.
case_linkCarryRebuild() {
  carry_trees
  local dirs dir before after
  dirs=$LAKE_CACHE_DIR/links/$SECOND_KEY.dirs.jsonl
  dir=$(realpath "$CASE_DIR/second/.lake/build/lib/lean/W")
  before=$(latest_stamp "$dirs" "$dir")
  put "$CASE_DIR/second/W/C.lean" 'def c : Nat := 9\n'
  in_second local_build --
  after=$(latest_stamp "$dirs" "$dir")
  stamp_k "the rebuild's stamp line of $dir" "$before" "$after" carried
  carry_check W.A=reused W.B=reused
  if resident_on; then
    local line
    line=$(candidate_line "$(olean W.A)") || line=''
    [ -n "$line" ] || wfail "no candidate line of $(olean W.A)"
    wexp "a counted name of W.A's .olean" "$(jq -r '[.names[]? | select(.counted)] | length > 0' <<<"${line:-{\}}")" true
    wexp "its latest stamp line's k at most the name's f" \
      "$(jq -r '[.names[]? | select(.counted) | (.latest.k <= .f)] | all' <<<"${line:-{\}}")" true
    wexp "its latest stamp line's f, the rebuild's flush" \
      "$(jq -r '[.names[]? | select(.counted) | .latest.f] | first // "none"' <<<"${line:-{\}}")" "${after%% *}"
    wexp "its own flush's stamp line, of the name's f" \
      "$(jq -r '[.names[]? | select(.counted) | (.own.f == .f)] | all' <<<"${line:-{\}}")" true
  fi
}

# As linkCarryRebuild, but the second tree rebuilds W.C with the artifact cache off (no name recorded, no stamp), then
# builds with it on: the unchanged modules' names do not count, and they are `linked`.
case_linkCarryCacheOff() {
  carry_trees
  put "$CASE_DIR/second/W/C.lean" 'def c : Nat := 9\n'
  in_second local_build LAKE_ARTIFACT_CACHE=false --
  in_second local_build --
  carry_check W.A=linked W.B=linked
}

# The second tree rebuilds only W.C's C object (its `.c` changed by the test, `+W.C:c.o.export`, which writes under
# `irDir` alone); another process removes W.A's recorded `.olean` name and makes it again as a hard link to the same
# file, and a Lake restore in a third tree records a later link of that file: the remade name does not count.
case_linkCarryNativeOnly() {
  carry_trees
  local second=$CASE_DIR/second real compiler pid
  in_second local_build -- +W.C:c.o.export
  test_exp -s "$second/.lake/build/ir/W/C.c"
  chmod u+w "$second/.lake/build/ir/W/C.c"
  printf '\n/* residentWatch linkCarryNativeOnly */\n' >> "$second/.lake/build/ir/W/C.c"
  real=$(command -v cc)
  compiler=$CASE_DIR/held-cc
  cat > "$compiler" <<'EOF'
#!/usr/bin/env bash
for arg in "$@"; do
  case "$arg" in
    */W/C.c|W/C.c)
      exec 9<> "$WATCH_CC_GATE"
      : > "$WATCH_CC_READY"
      IFS= read -r -t 120 -u 9 release || exit 99
      break ;;
  esac
done
exec "$WATCH_CC_REAL" "$@"
EOF
  chmod +x "$compiler"
  mkfifo "$CASE_DIR/cc-gate"
  (exec env LAKE_RESIDENT=0 LEAN_CC="$compiler" WATCH_CC_REAL="$real" WATCH_CC_READY="$CASE_DIR/cc-ready" \
    WATCH_CC_GATE="$CASE_DIR/cc-gate" "$LAKE" --dir "$second" build +W.C:c.o.export > "$CASE_DIR/cc.out" 2>&1) &
  pid=$!
  track_bg "$pid"
  wait_file "$CASE_DIR/cc-ready" 120 || { cat "$CASE_DIR/cc.out"; fail "$CASE: the C object build did not reach its compiler"; }
  rm "$(olean W.A "$second")"
  ln "$(olean W.A)" "$(olean W.A "$second")"
  printf 'go\n' > "$CASE_DIR/cc-gate"
  wait "$pid" || { cat "$CASE_DIR/cc.out"; fail "$CASE: the C object build failed"; }
  expect_local "$pid" off
  copy_fixture "$CASE_DIR/third" plain carry
  (cd "$CASE_DIR/third" && local_build --)
  carry_check W.A=linked
}

# After the second tree's flush, another process makes a file in a directory of its recorded names; then a Lake build
# of the second tree that records a name there: the earlier names do not count. Then the same with a name removed and
# made again as a hard link to the same file.
case_linkCarryBroken() {
  carry_trees
  local second=$CASE_DIR/second
  put "$second/.lake/build/lib/lean/W/extra" 'x\n'
  rm "$(olean W.B "$second")"
  in_second local_build --
  carry_check W.A=linked
  rm "$(olean W.C "$second")"
  ln "$(olean W.C)" "$(olean W.C "$second")"
  rm "$(olean W.B "$second")"
  in_second local_build --
  carry_check W.C=linked
}

# A build of the second tree runs `scribble` (a write into W's output directory that stamps nothing); then the rebuild
# of the edited W.C there, with W.B's `.olean` removed so that the rebuild restores it and records it: W.A's earlier
# names do not count, W.B's restored `.olean` name does; then the second tree rebuilds W.C once more: its check finds
# the directory as the first rebuild's line gives it, so W.B's `.olean` name still counts and W.A's still does not.
# W.B's other outputs in those directories keep only their earlier names, which do not count, so W.B is `linked` too:
# the names are read on the candidate lines.
case_linkCarryUnstamped() {
  carry_trees
  local second=$CASE_DIR/second
  in_second local_build -- scribble
  put "$second/W/C.lean" 'def c : Nat := 9\n'
  rm "$(olean W.B "$second")"
  in_second local_build --
  carry_check W.A=linked W.B=linked
  wcounted "$(olean W.B)" true
  wcounted "$(olean W.A)" false
  put "$second/W/C.lean" 'def c : Nat := 10\n'
  in_second local_build --
  carry_check W.A=linked W.B=linked
  wcounted "$(olean W.B)" true
  wcounted "$(olean W.A)" false
}

# The second tree's lakefile changed so that its load writes a file into W's output directory (`run_io`) before the
# build's first function; that build rebuilds W.C: W.A's names do not count.
case_linkCarryEarlyWrite() {
  carry_trees
  local second=$CASE_DIR/second
  printf '\ndef earlyWrite : Unit :=\n  run_io IO.FS.writeFile ".lake/build/lib/lean/W/early.txt" "early\\n"\n' >> "$second/lakefile.lean"
  put "$second/W/C.lean" 'def c : Nat := 9\n'
  in_second local_build --
  carry_check W.A=linked
}

# A build of the second tree whose check passes, at its first act (W.C's `buildAction`); before its flush, another
# writer (here this test, under the record's lock, as a `lake cache` command's flush) stamps the same directory: the
# build's stamp line has its own `k`, and the names from before do not count.
case_linkCarryInterleave() {
  carry_trees
  local second=$CASE_DIR/second dirs lock dir carry=$CASE_DIR/interleave-carry.jsonl injected=
  dirs=$LAKE_CACHE_DIR/links/$SECOND_KEY.dirs.jsonl
  lock=$LAKE_CACHE_DIR/links/$SECOND_KEY.lock
  dir=$(realpath "$second/.lake/build/lib/lean/W")
  put "$second/W/C.lean" 'def c : Nat := 9\n'
  local recorded=1
  have_record "$dirs" || recorded=0
  hold_lock "$lock"
  (exec env LAKE_RESIDENT=0 "LAKE_LINK_CARRY_LOG=$carry" "$LAKE" --dir "$second" build > "$CASE_DIR/interleave.out" 2>&1) &
  local writer=$!
  track_bg "$writer"
  poll 120 grep -q 'Built W.C' "$CASE_DIR/interleave.out" || { release_lock; fail "$CASE: the second tree did not build W.C"; }
  if [ "$recorded" = 1 ]; then
    injected=$("$PYTHON" -c 'import json, os, sys
dirs, d = sys.argv[1], sys.argv[2]
rows = [json.loads(l) for l in open(dirs) if l.strip()][1:]
f = 1 + max([r.get("f", 0) for r in rows] + [0])
st = os.stat(d)
with open(dirs, "a") as out:
    out.write(json.dumps({"dir": d, "d": st.st_dev, "i": st.st_ino, "c": st.st_ctime_ns, "f": f, "k": f}) + "\n")
print(f)' "$dirs" "$dir")
  fi
  release_lock
  wait "$writer" || { cat "$CASE_DIR/interleave.out"; fail "$CASE: the second tree's build failed"; }
  expect_local "$writer" off
  # The check ran before 'Built W.C', so before the line that the test wrote
  carry_expect "the second tree's build" "$carry" 0 true buildAction
  if [ -n "$injected" ]; then
    stamp_k "the build's stamp line of $dir" "$injected $injected" "$(latest_stamp "$dirs" "$dir")" own
  fi
  carry_check W.A=linked
}

# A record whose files a flush rewrites (both larger than twice their headers' `size` and 1 MiB): the first tree's keep
# counts the same names, and marks the same keys, before and after the rewrite. The flush is that of a rebuild of an
# edited W.C in the second tree, a change that Lake stamps, so the carry keeps the directory's earlier names.
case_linkCarryCompact() {
  carry_trees
  local second=$CASE_DIR/second before after
  restart_process
  wb0 --
  wait_watch_on
  wb0 --
  wobj
  before=$(wq '[.modules[]? | "\(.module)=\(.outcome)"] | sort | join(" ")')
  inflate "$LAKE_CACHE_DIR/links/$SECOND_KEY.jsonl"
  inflate "$LAKE_CACHE_DIR/links/$SECOND_KEY.dirs.jsonl"
  put "$second/W/C.lean" 'def c : Nat := 7\n'
  in_second local_build --
  [ "$(fsize "$LAKE_CACHE_DIR/links/$SECOND_KEY.jsonl")" -lt $((1024 * 1024)) ] ||
    wfail "the second tree's flush did not rewrite its record"
  restart_process
  wb0 --
  wait_watch_on
  against_fresh --
  wobj
  after=$(wq '[.modules[]? | "\(.module)=\(.outcome)"] | sort | join(" ")')
  wexp "the second builds' outcomes after the rewrite" "$after" "$before"
}

# No-change builds of the first tree that its kept store serves run no function, so there is no act that triggers the
# carry check, no check and no flush: its record keeps its size and modification time, each build's LAKE_LINK_CARRY_LOG
# line gives no check, and `carryNs` is 0.
case_linkCarryIdle() {
  # Set before the first tree's process starts, so that the builds below run in that process also where the key still
  # holds the variable
  export LAKE_LINK_CARRY_LOG=$WORK/$CASE/carry.jsonl
  carry_trees
  # A build does not stamp a source changed less than 2 s before it starts (`maySourceStamp`), and a later build writes
  # that stamp, an act that triggers the carry check: with the process off, `carry_trees`' builds come right after the
  # copy, so one more build 3 s later writes the stamps before the no-change builds that the case is about
  sleep 3
  wb0 --
  local key rec dirs before from n
  key=$(rkey "$TREE")
  rec=$LAKE_CACHE_DIR/links/$key.jsonl
  dirs=$LAKE_CACHE_DIR/links/$key.dirs.jsonl
  have_record "$rec" || return 0
  have_record "$dirs" || return 0
  before=$(stat -c '%s %y' -- "$rec" "$dirs")
  for n in first second; do
    from=$(fsize "$LAKE_LINK_CARRY_LOG")
    against_fresh --
    settle
    carry_expect "the $n no-change build" "$LAKE_LINK_CARRY_LOG" "$from" false null 0
  done
  test_exp "$(stat -c '%s %y' -- "$rec" "$dirs")" = "$before"
  if resident_on; then wobj; wexp "carryNs" "$(wq '.carryNs')" 0; fi
}

if ! declare -F "case_$CASE" > /dev/null; then fail "residentWatch has no case $CASE"; fi
"case_$CASE"
watch_end
resident_end
