#!/usr/bin/env bash
# LINUX-2856, rule 9's moved check (S18): each Lake build runs the link record's check once, at its first act that can
# change a name in a directory under a package's build directory or the Lake cache, and that act waits for it; a build
# that makes no such act runs no check and writes nothing of the record. Each case is a row of the plan's state table
# that names linkCarryLazy. The run takes the process's mode from its environment (`resident_on`): with LAKE_RESIDENT=0
# every build runs with the process off; else the build that a row is about runs in its tree's resident process.
#
# - lazyNoAct: a no-change build of a tree whose record holds stamp lines runs no check and writes nothing of the record.
# - lazyRebuild: the second tree rebuilds an edited module; the check runs at `buildAction` and carries the directory.
# - lazyStaleRestore: a source set back to an earlier text is restored from the cache; the restore's line carries.
# - lazyResidentWriter: the first tree's process rebuilds an edited module; the check runs inside its job.
# - lazyUserWrite: a `needs` target writes into the output directory before Lake's first act; the chain breaks.
# - lazyOneCheck: eight modules of one directory rebuild at once; one check, before any of them writes.
# - lazyStampWrite: a source whose modification time alone changed; the stamp writer is the first act.
# - lazyRecache: an up-to-date output whose cache entry is gone is cached again; `Cache.saveArtifactIfMatches` acts first.
# - lazyBuildArchive: a dependency's current build archive is unpacked; `Package.fetchBuildArchive` acts first.
# - lazyPackLtar: `lake build +W.A:ltar` packs the module's archive; `Module.packLtar` acts first.
#
# The shapes these cases read:
# - LAKE_LINK_CARRY_LOG: one line for each build, with the process off and on, `{"check": <bool>, "trigger": <name or
#   null>, "carryNs": <n>, "names": <n>}`.
# - Rule 9's link record of a tree, `<LAKE_CACHE_DIR>/links/<key>.jsonl` (a header line, then `{"p", "d", "i", "pd",
#   "pi", "c", "f"}` for each recorded name) and `<key>.dirs.jsonl` (a header line, then `{"dir", "d", "i", "c", "f",
#   "k"}` for each stamped directory), `<key>` the first 32 hexadecimal digits of the SHA-256 of the real path of the
#   workspace's root.
# - With the process on, the watch log (LAKE_RESIDENT_WATCH_LOG): each build's object (`"kind": "build"`), with
#   `carryNs`, `carryTrigger` (the name of the trigger that ran the check, or null), `modules` and `keep`; the
#   `classes` line of each build's start; and the keep's `candidate` lines, as residentWatch reads them.
#
# LINK_CARRY_LAZY_CASES='<case> ...' runs only the named cases (default: every case). Each case runs alone, in a run of
# this script of its own (LINK_CARRY_LAZY_CASE=<case>), and the test fails after the last one where any failed. A
# failed assertion prints a `CARRY-FAIL:` line and fails its case at the case's end, so that a run shows each one. Each
# case keeps the carry log lines of the build that its row is about in `produced.<case>.<off|on>.carry.jsonl`, and prints
# each as `carry-line <case> <off|on> <line>`, since a test run outside the tree keeps only its output.
ALL_CASES=(lazyNoAct lazyRebuild lazyStaleRestore lazyResidentWriter lazyUserWrite lazyOneCheck lazyStampWrite
  lazyRecache lazyBuildArchive lazyPackLtar)
if [ -z "${LINK_CARRY_LAZY_CASE:-}" ]; then
  ./clean.sh
  failed=()
  for c in ${LINK_CARRY_LAZY_CASES:-${ALL_CASES[*]}}; do
    rc=0
    LINK_CARRY_LAZY_CASE=$c ./test.sh || rc=$?
    echo "linkCarryLazy case $c: exit $rc"
    if [ "$rc" != 0 ]; then failed+=("$c"); fi
  done
  if [ ${#failed[@]} -gt 0 ]; then echo "FAIL: linkCarryLazy cases ${failed[*]}"; exit 1; fi
  exit 0
fi
CASE=$LINK_CARRY_LAZY_CASE
source ../common.sh
source ../resident-lib.sh

# The resident process and these helpers read Linux's /proc
if [ "$UNAME" != Linux ]; then
  echo "SKIP: linkCarryLazy $CASE: off Linux"
  exit 0
fi

resident_setup
MODE=on
if ! resident_on; then MODE=off; fi
CASE_DIR=$RESIDENT_TEST_DIR/work/$CASE
mkdir -p "$CASE_DIR"
CARRY_LOG=$CASE_DIR/carry.jsonl
# The first tree's process and the second tree's run at once
export LAKE_RESIDENT_POD_MAX=2
# Rule 9 records the links of the artifact cache, which is off unless a setting turns it on
export LAKE_CACHE_DIR=$CASE_DIR/cache LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
unset LAKE_REMOTE_EXEC LAKE_REMOTE_CACHE LAKE_REMOTE_CACHE_QUEUE LAKE_KEPT_CHECKER LAKE_KEPT_EXCLUDE \
  LAKE_RESIDENT_ENV_IGNORE LAKE_RESIDENT_WATCH LAKE_RESIDENT_WATCH_LOG LAKE_LINK_CARRY_LOG
CFAILS=()

# --- Deferred assertions ---

# cfail MESSAGE: records a failed assertion; the case fails at its end
cfail() {
  CFAILS+=("$*")
  echo "CARRY-FAIL: $CASE: $*"
}
# cexp WHAT GOT WANT: records a failure where GOT is not WANT
cexp() {
  if [ "$2" != "$3" ]; then cfail "$1: want $3, got $2"; fi
}

# --- The case's trees ---

# copy_fixture DEST FIXTURE [OVERLAY]: DEST becomes a copy of this directory's FIXTURE, with OVERLAY's files over it (an
# overlay's lakefile.lean replaces the fixture's lakefile.toml). The copies keep the fixtures' modes, and CI checks out
# tracked files read-only, so each copy is made writable before anything writes into it.
copy_fixture() {
  mkdir -p "$1"
  cp -a "$RESIDENT_TEST_DIR/$2/." "$1/"
  chmod -R u+w "$1"
  if [ -n "${3:-}" ]; then
    if [ -f "$RESIDENT_TEST_DIR/$3/lakefile.lean" ]; then rm -f "$1/lakefile.toml"; fi
    cp -a "$RESIDENT_TEST_DIR/$3/." "$1/"
    chmod -R u+w "$1"
  fi
}

# olean MODULE TREE: the path of MODULE's `.olean` in TREE
olean() { printf '%s/.lake/build/lib/lean/%s.olean\n' "$2" "${1//.//}"; }

dirs_file() { printf '%s/links/%s.dirs.jsonl\n' "$LAKE_CACHE_DIR" "$(rkey "$1")"; }
names_file() { printf '%s/links/%s.jsonl\n' "$LAKE_CACHE_DIR" "$(rkey "$1")"; }

# two_trees [OVERLAY]: the first tree (TREE, CASE_DIR/tree) and the second (SECOND, CASE_DIR/second), each a copy of the
# fixture `tree` with OVERLAY over it, on the case's Lake cache: a fresh Lake builds the first, which fills the cache,
# then the second, which restores the same outputs and records their names, so that the second tree's record stamps
# `W`'s output directory (LIB2, its real path; DIRS2 and NAMES2, the record's files)
two_trees() {
  TREE=$CASE_DIR/tree SECOND=$CASE_DIR/second
  copy_fixture "$TREE" tree "${1:-}"
  copy_fixture "$SECOND" tree "${1:-}"
  (cd "$TREE" && lb --)
  (cd "$SECOND" && lb --)
  test_exp "$(olean W.A "$TREE")" -ef "$(olean W.A "$SECOND")"
  LIB2=$(realpath "$SECOND/.lake/build/lib/lean/W")
  DIRS2=$(dirs_file "$SECOND")
  NAMES2=$(names_file "$SECOND")
  test_exp -f "$DIRS2"
  test_exp -f "$NAMES2"
}

# --- Builds ---

# lb [NAME=VALUE ...] -- ARGS: a fresh Lake's build here (LAKE_RESIDENT=0), which must succeed
lb() {
  build LAKE_RESIDENT=0 "$@"
  cat "$RB_OUT"
  want_exit 0
  expect_local "$RB_PID" off
}

# settle: with the process on, waits (at most 30 s) until the last build's process reads idle, which it does once that
# build's keep ended and it wrote that build's lines
settle() {
  resident_on || return 0
  local b rec
  b=$(builder_of "$RB_PID")
  rec=$(resident_record "$b") || return 0
  wait_rec_state "$rec" idle 30 || cfail "the process $b does not read idle within 30 s"
}

# rb WATCH [NAME=VALUE ...] -- ARGS: `lake build ARGS` here in the run's mode (with the process on, in this tree's
# resident process, whose watch log is WATCH), which must succeed
rb() {
  local watch=$1
  shift
  build "LAKE_RESIDENT_WATCH_LOG=$watch" "$@"
  cat "$RB_OUT"
  want_exit 0
  expect_resident "$RB_PID"
  settle
}

# tb WATCH [NAME=VALUE ...] -- ARGS: the build that the case's row is about, as `rb`, with LAKE_LINK_CARRY_LOG; sets
# CLINES, the lines that it appended to the carry log, and with the process on WOBJ, its object of the watch log WATCH
tb() {
  local watch=$1 from wfrom
  from=$(fsize "$CARRY_LOG")
  wfrom=$(fsize "$watch")
  shift
  rb "$watch" "LAKE_LINK_CARRY_LOG=$CARRY_LOG" "$@"
  CLINES=$(tail -c +$((from + 1)) "$CARRY_LOG" 2>/dev/null) || CLINES=
  if [ -n "$CLINES" ]; then
    printf '%s\n' "$CLINES" >> "$RESIDENT_TEST_DIR/produced.$CASE.$MODE.carry.jsonl"
    while IFS= read -r l; do printf 'carry-line %s %s %s\n' "$CASE" "$MODE" "$l"; done <<<"$CLINES"
  fi
  WOBJ='{}'
  if resident_on; then
    WOBJ=$(tail -c +$((wfrom + 1)) "$watch" | jq -c -s 'map(select(.kind == "build")) | .[0] // {}') || WOBJ='{}'
  fi
}

# --- The carry log, the record and the watch log ---

# cfield FIELD: FIELD of the build's carry log line (`null` where it has none)
cfield() { jq -r --arg f "$1" '.[$f]' <<<"$CLINES" 2>/dev/null || echo "(not JSON)"; }

# carry_line CHECK TRIGGER [CARRYNS]: the build appended one line to LAKE_LINK_CARRY_LOG, with `check` CHECK, `trigger`
# TRIGGER (`null` for none; `-` for any) and, where given, `carryNs` CARRYNS
carry_line() {
  local n
  n=$(grep -c . <<<"$CLINES" || true)
  if [ "$n" != 1 ]; then
    cfail "LAKE_LINK_CARRY_LOG: the build appended $n lines, not one (want check $1, trigger $2)"
    return 0
  fi
  cexp "LAKE_LINK_CARRY_LOG check" "$(cfield check)" "$1"
  if [ "$2" != - ]; then cexp "LAKE_LINK_CARRY_LOG trigger" "$(cfield trigger)" "$2"; fi
  if [ -n "${3:-}" ]; then cexp "LAKE_LINK_CARRY_LOG carryNs" "$(cfield carryNs)" "$3"; fi
}

# name_f FILE PATH: the `f` of the last line of the names file FILE that names PATH, or `none`
name_f() {
  local out
  out=$(jq -r -s --arg p "$2" '[.[1:][] | select(.p? == $p) | .f] | last // "none"' "$1" 2>/dev/null) || out=none
  printf '%s\n' "$out"
}

# stamp_carried WHAT BEFORE AFTER: AFTER (`<f> <k>` of the directory's latest stamp line after the build) is the
# build's own line, and takes the `k` of BEFORE, the latest line before it: the build's check found the directory as
# that line gives it
stamp_carried() {
  local f0 k0 f1 k1
  if [ "$2" = none ] || [ "$3" = none ]; then cfail "$1: no stamp line before ($2) or after ($3) the build"; return 0; fi
  read -r f0 k0 <<<"$2"
  read -r f1 k1 <<<"$3"
  [ "$f1" -gt "$f0" ] || cfail "$1: the build wrote no stamp line (latest f $f1, before $f0)"
  cexp "$1: k of the build's stamp line" "$k1" "$k0"
}

# stamp_own WHAT BEFORE AFTER: as `stamp_carried`, but AFTER has its own `k`: the build's check found the directory
# changed since BEFORE
stamp_own() {
  local f0 k0 f1 k1
  if [ "$2" = none ] || [ "$3" = none ]; then cfail "$1: no stamp line before ($2) or after ($3) the build"; return 0; fi
  read -r f0 k0 <<<"$2"
  read -r f1 k1 <<<"$3"
  [ "$f1" -gt "$f0" ] || cfail "$1: the build wrote no stamp line (latest f $f1, before $f0)"
  cexp "$1: k of the build's stamp line" "$k1" "$f1"
}

# first_keep: with the process on, a new resident process of the first tree builds it twice, the second time once its
# watch is `on`: its keep at the first build reads the second tree's record for its candidates, and the second build
# reuses what that keep counted. W1OBJ is the second build's object of the first tree's watch log, W1CLASSES that
# build's `classes` line (empty where it has none). The current directory becomes the first tree.
first_keep() {
  resident_on || return 0
  local watch=$CASE_DIR/watch-first.jsonl from
  cd "$TREE"
  rb "$watch" --
  wait_watch_on
  from=$(fsize "$watch")
  rb "$watch" --
  W1OBJ=$(tail -c +$((from + 1)) "$watch" | jq -c -s 'map(select(.kind == "build")) | .[0] // {}') || W1OBJ='{}'
  W1CLASSES=$(tail -c +$((from + 1)) "$watch" | jq -c -s 'map(select(.kind == "classes")) | .[0] // empty') ||
    W1CLASSES=''
}

# wmod MODULE OUTCOME: the first tree's second build gives MODULE the outcome OUTCOME (`dirty`: checked or built)
wmod() {
  local got
  got=$(jq -r --arg m "$1" '[.modules[]? | select(.module == $m)] | .[0].outcome // "none"' <<<"$W1OBJ" 2>/dev/null) ||
    got=none
  if [ "$2" = dirty ]; then
    case $got in checked | built) ;; *) cfail "the first tree's second build: module $1: want checked or built, got $got" ;; esac
  else
    cexp "the first tree's second build: module $1's outcome" "$got" "$2"
  fi
}

# w1_linked: the key of each unit that the first tree's second build's `classes` line gives the class `linked`; fails
# where that build has no `classes` line with a `units` array
w1_linked() {
  [ -n "$W1CLASSES" ] || return 1
  jq -r 'if (.units | type) == "array" then .units[] | select(.classes | index("linked")) | .key
    else error("no units array") end' <<<"$W1CLASSES" 2>/dev/null
}

# wcounted PATH true|false: the first tree's keep read PATH as a candidate, and PATH's last candidate line has a counted
# name (true) or none (false)
wcounted() {
  local line
  line=$(jq -c --arg p "$1" 'select(.kind == "candidate" and .path == $p)' "$CASE_DIR/watch-first.jsonl" 2>/dev/null |
    tail -n 1) || line=''
  if [ -z "$line" ]; then cfail "the first tree's watch log has no candidate line of $1"; return 0; fi
  cexp "a counted name of $1" "$(jq -r '[.names[]? | select(.counted)] | length > 0' <<<"$line")" "$2"
}

# ============================================================================================================
# The cases: one for each row of the state table that names linkCarryLazy
# ============================================================================================================

# A no-change build of the second tree, whose record holds stamp lines (with the process on, a new process's first
# build, which at c9bb2874 runs the check at its fallback's start), makes no act of rule 9's trigger list: no check and
# no flush. A no-change build before it writes what the restore's build left to write.
case_lazyNoAct() {
  two_trees
  local before
  cd "$SECOND"
  # A build does not stamp a source changed less than 2 s before it starts (`maySourceStamp`), and a later build writes
  # that stamp: `two_trees` copied the sources just now, so the settling build starts 3 s later
  sleep 3
  lb --
  before=$(stat -c '%s %y' -- "$NAMES2" "$DIRS2")
  tb "$CASE_DIR/watch-second.jsonl" --
  carry_line false null 0
  if resident_on; then cexp "the watch log's build object: carryNs" "$(jq -r '.carryNs' <<<"$WOBJ")" 0; fi
  cexp "the second tree's link record: sizes and modification times" "$(stat -c '%s %y' -- "$NAMES2" "$DIRS2")" "$before"
}

# The second tree edits W.C, whose output directory also holds W.A's and W.B's names, and Lake rebuilds it there: the
# check runs at the rebuild's first act, `buildAction` of W.C's job, and finds the directory as its latest stamp line
# gives it, so the rebuild's stamp line takes that line's `k`; with the process on, the first tree's keep counts W.A's
# names, and W.A and W.B reuse.
case_lazyRebuild() {
  two_trees
  local before after
  before=$(latest_stamp "$DIRS2" "$LIB2")
  put "$SECOND/W/C.lean" 'def c : Nat := 9\n'
  cd "$SECOND"
  tb "$CASE_DIR/watch-second.jsonl" --
  after=$(latest_stamp "$DIRS2" "$LIB2")
  stamp_carried "the rebuild's stamp line of $LIB2" "$before" "$after"
  carry_line true buildAction
  first_keep
  if resident_on; then
    wcounted "$(olean W.A "$TREE")" true
    wmod W.A reused
    wmod W.B reused
    local linked
    if linked=$(w1_linked); then
      cexp "units with the class linked at the first tree's second build" "$(grep -c . <<<"$linked" || true)" 0
    else
      cfail "the first tree's second build has no classes line with a units array"
    fi
  fi
}

# The second tree rebuilds an edited W.C, then sets W.C's source back to its earlier text, as a checkout does (in the
# source's directory, not the output directory), so that its build finds W.C's trace stale and the cache's entries
# current: `Module.clearOutputArtifacts` removes the outputs under `.reuse` before `writeFetchTrace` and the restore, and
# the check runs before that removal. The restore's stamp line takes the directory's latest line's `k`, and the restored
# `.olean` name is in the record with the flush's `f`.
case_lazyStaleRestore() {
  two_trees
  local before after
  put "$SECOND/W/C.lean" 'def c : Nat := 41\n'
  (cd "$SECOND" && lb --)
  before=$(latest_stamp "$DIRS2" "$LIB2")
  cp "$RESIDENT_TEST_DIR/tree/W/C.lean" "$SECOND/W/C.lean"
  cd "$SECOND"
  tb "$CASE_DIR/watch-second.jsonl" --
  after=$(latest_stamp "$DIRS2" "$LIB2")
  stamp_carried "the restore's stamp line of $LIB2" "$before" "$after"
  cexp "the flush of the restored name $LIB2/C.olean" "$(name_f "$NAMES2" "$LIB2/C.olean")" "${after%% *}"
}

# The first tree's process, idle with its watch on, builds the first tree after the test edits W.C's source: the
# process's job rebuilds W.C, and the check runs at that job's first act, `buildAction`, inside the job, before any
# write into the output directory. The rebuild's stamp line takes the directory's latest line's `k` in the first tree's
# record, and the build object gives `carryNs` above 0 and the trigger `buildAction`.
case_lazyResidentWriter() {
  two_trees
  local watch=$CASE_DIR/watch-first.jsonl lib dirs before after ns
  lib=$(realpath "$TREE/.lake/build/lib/lean/W")
  dirs=$(dirs_file "$TREE")
  cd "$TREE"
  # Every build of the case sets the carry log, so that the build that the row is about runs in the process that these
  # builds started also where the key still holds the variable
  rb "$watch" "LAKE_LINK_CARRY_LOG=$CARRY_LOG" --
  wait_watch_on
  rb "$watch" "LAKE_LINK_CARRY_LOG=$CARRY_LOG" --
  before=$(latest_stamp "$dirs" "$lib")
  put W/C.lean 'def c : Nat := 9\n'
  tb "$watch" --
  after=$(latest_stamp "$dirs" "$lib")
  stamp_carried "the rebuild's stamp line of $lib" "$before" "$after"
  if resident_on; then
    # The row's state: the process that built the first tree is idle when the build comes, and runs it
    cexp "the build's newProcess" "$(rfield "$RB_PID" newProcess)" false
    ns=$(jq -r '.carryNs // 0' <<<"$WOBJ")
    [ "$ns" -gt 0 ] 2>/dev/null || cfail "the watch log's build object: carryNs: want above 0, got $ns"
    cexp "the watch log's build object: carryTrigger" "$(jq -r '.carryTrigger' <<<"$WOBJ")" buildAction
  fi
}

# As lazyRebuild, but the trees' library `W` needs a target whose function writes a file into W's output directory with
# plain IO, which it does in the second tree's build, before Lake's first act: the check, at the rebuild's first act,
# finds the directory changed, so the rebuild's stamp line has its own `k`; with the process on, W.A's names do not count
# at the first tree's keep, and W.A is `linked` and checked.
case_lazyUserWrite() {
  two_trees userwrite
  local before after
  before=$(latest_stamp "$DIRS2" "$LIB2")
  put "$SECOND/W/C.lean" 'def c : Nat := 9\n'
  : > "$SECOND/user-write"
  cd "$SECOND"
  tb "$CASE_DIR/watch-second.jsonl" --
  test_exp -f .lake/build/lib/lean/W/user.txt
  after=$(latest_stamp "$DIRS2" "$LIB2")
  stamp_own "the rebuild's stamp line of $LIB2" "$before" "$after"
  first_keep
  if resident_on; then
    wcounted "$(olean W.A "$TREE")" false
    wmod W.A dirty
    local linked
    if ! linked=$(w1_linked); then
      cfail "the first tree's second build has no classes line with a units array"
    elif ! grep -q 'W\.A' <<<"$linked"; then
      cfail "the first tree's second build: W.A's unit does not have the class linked"
    fi
  fi
}

# The second tree edits the sources of eight modules whose outputs share W's output directory, then a build with eight
# build slots rebuilds them in eight jobs: the first job's trigger runs the check, and the others wait for it. The line
# gives `check: true`; each new `.olean` name is in the record with the flush's `f`; and the directory's stamp line takes
# its latest line's `k`, which a check run after another job's first write could not give.
case_lazyOneCheck() {
  two_trees
  local before after i
  before=$(latest_stamp "$DIRS2" "$LIB2")
  for i in 1 2 3 4 5 6 7 8; do put "$SECOND/W/M$i.lean" "def m$i : Nat := $((i + 100))\n"; done
  cd "$SECOND"
  tb "$CASE_DIR/watch-second.jsonl" LEAN_NUM_THREADS=8 --
  after=$(latest_stamp "$DIRS2" "$LIB2")
  carry_line true -
  for i in 1 2 3 4 5 6 7 8; do
    cexp "the flush of the new name $LIB2/M$i.olean" "$(name_f "$NAMES2" "$LIB2/M$i.olean")" "${after%% *}"
  done
  stamp_carried "the rebuild's stamp line of $LIB2" "$before" "$after"
}

# The test changes the modification time of W.A's source in the second tree and not its bytes, and the tree builds: the
# build keeps W.A's outputs and refreshes its source's stamp, and `writeStampChanges` is its first act of the trigger
# list, so the check runs there, before it creates its temporary file in the package's build directory.
case_lazyStampWrite() {
  two_trees
  touch -m -d '2001-01-01 00:00:00' "$SECOND/W/A.lean"
  cd "$SECOND"
  tb "$CASE_DIR/watch-second.jsonl" --
  carry_line true writeStampChanges
}

# The test removes the Lake cache's entry of the second tree's static library, an up-to-date output, which the tree
# keeps, and the tree builds it again: `recacheArtifact?` saves it into the cache again through
# `Cache.saveArtifactIfMatches`, whose check runs before its `setAccessRightsIfChanged` of the output.
case_lazyRecache() {
  two_trees
  local lib entry
  cd "$SECOND"
  lb -- W:static
  lib=$(find .lake/build -type f -name '*W.a' -print -quit)
  [ -n "$lib" ] || fail "$CASE: W:static left no static library in .lake/build"
  entry=$(find "$LAKE_CACHE_DIR/artifacts" -type f -samefile "$lib" -print -quit)
  [ -n "$entry" ] || fail "$CASE: the static library $lib has no cache entry"
  rm "$entry"
  tb "$CASE_DIR/watch-second.jsonl" -- W:static
  carry_line true Cache.saveArtifactIfMatches
}

# The dependency `dep`'s build archive is current, as `noRelease` makes it (packed with `lake pack`, its trace holding
# the hash of its release URL, so that nothing is downloaded), its build directory is removed, and the test runs
# `lake build dep:release`: `Package.fetchBuildArchive` unpacks the archive into a new build directory with no
# `buildAction`, and the check runs there, before its `untar`.
case_lazyBuildArchive() {
  unset LAKE_ARTIFACT_CACHE LAKE_RESTORE_ARTIFACTS
  TREE=$CASE_DIR/tree
  copy_fixture "$TREE" release
  cd "$TREE/dep"
  git init -q
  git checkout -q -b master
  git config user.name test
  git config user.email test@example.com
  git add --all
  git commit -q -m "initial commit"
  git -c tag.gpgSign=false tag release
  cd "$TREE"
  test_run update
  mkdir -p .lake/packages/dep/.lake/build
  test_run -d .lake/packages/dep pack
  test_exp -f .lake/packages/dep/.lake/release.tgz
  # `Hash.ofString` of https://example.com/releases/download/release/release.tgz, as noRelease writes it
  echo 4225503363911572621 > .lake/packages/dep/.lake/release.tgz.trace
  rm -rf .lake/packages/dep/.lake/build
  tb "$CASE_DIR/watch.jsonl" -- dep:release
  carry_line true Package.fetchBuildArchive
  test_exp -d .lake/packages/dep/.lake/build
}

# The second tree's W.A is built, its `.ltar` absent and its outputs kept, and the test runs `lake build +W.A:ltar`:
# `Module.recBuildLtar` calls `Module.packLtar` with no `buildAction`, whose check runs before `leantar` writes W.A's
# `.ltar` into its output directory.
case_lazyPackLtar() {
  two_trees
  cd "$SECOND"
  rm -f .lake/build/ir/W/A.ltar
  tb "$CASE_DIR/watch-second.jsonl" -- +W.A:ltar
  carry_line true Module.packLtar
  test_exp -s .lake/build/ir/W/A.ltar
}

if ! declare -F "case_$CASE" > /dev/null; then fail "linkCarryLazy has no case $CASE"; fi
"case_$CASE"
if [ ${#CFAILS[@]} -gt 0 ]; then fail "$CASE: ${#CFAILS[@]} assertions failed, the first: ${CFAILS[0]}"; fi
echo "linkCarryLazy $CASE: passed"
resident_end
