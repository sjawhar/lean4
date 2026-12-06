#!/usr/bin/env bash
source ../common.sh
source ../resident-lib.sh

./clean.sh

# The client's log line (plan.md, "The client's log line"): one JSON end line for each `lake build`, with every field,
# for a build that a resident process handled and for each `reason` a client gives when it builds as today; the D5 case
# `off` (this test sets LAKE_RESIDENT=0 on one command); and a client that cannot append its line, which builds
# unchanged and prints nothing about it. The start line (`phase: "start"`) and `../resident-pid.sh`, which reads it
# (the S10 and D2 row "the builder's pid can be read while its build runs"): `startLine` (while a resident process runs a
# build held at a barrier, the log holds one start line of its client, naming that process, with the client's start
# time and no `exit`, and the helper prints that process; then one end line with the same builder), `startLinePidReuse`
# (a fixture log: the helper ignores an older start line under the client's pid with another start time, and an end line
# before the given offset), `startLineLocal` (a `pod-busy` build and a LAKE_RESIDENT=0 build write no start line, and the
# helper prints the client's pid, at once under LAKE_RESIDENT=0).

# The process and its record are read from Linux's /proc
if [ "$UNAME" != Linux ]; then
  echo "Skipping test: the resident Lake process is read through Linux's /proc"
  exit 0
fi

resident_setup
HERE=$PWD
# The run may set its own values (c-suites sets LAKE_RESIDENT_POD_MAX=24 and its LAKE_RESIDENT_IDLE): fix them for this
# test's own directory. One process at a time, for the case `podBusy`.
export LAKE_RESIDENT_POD_MAX=1 LAKE_RESIDENT_IDLE=1800

copy_to_work log sandbox
WORK=$(pwd -P)
cd log
WS=$(pwd -P)
# The settings of the lakefile's targets `nested` and `slow`, the same for every build of the test
RESIDENT_LOG_LAKE=$(command -v "$LAKE")
export RESIDENT_LOG_LAKE RESIDENT_LOG_INNER=$WS/inner RESIDENT_LOG_NESTED_PID=$WORK/nested.pid
export RESIDENT_LOG_GO=$WORK/go RESIDENT_LOG_STARTED=$WORK/started
# A copy of this test's Lake at another path (case `otherLakeBuild`) finds Lake's home through LAKE_HOME where it is
# not beside `lean`: set it, as `lake env` does, for every build of the test
if [ -z "${LAKE_HOME:-}" ]; then
  LAKE_HOME=$(cd "$WORK" && "$LAKE" env printenv LAKE_HOME)
  export LAKE_HOME
fi

UNCOVERED=
log_cleanup() {
  local rc=$? j
  set +e
  # Release a held `slow` build, and stop the clients and the stand-in client that a failed case leaves running
  touch "$RESIDENT_LOG_GO"
  for j in $(jobs -p); do kill "$j" 2>/dev/null; done
  if [ -n "$UNCOVERED" ]; then rm -rf "$UNCOVERED"; fi
  (exit $rc)
  resident_cleanup
}
trap log_cleanup EXIT

# --- Helpers ---

# on: whether the run has the process on (each assertion about a live process runs only then)
on() { [ "$RESIDENT_OFF" = 0 ]; }

now_ms() { date +%s%3N; }

# record_of PID: the record in the test's directory whose `pid` is PID; fails (prints nothing) where none is
record_of() {
  local f
  for f in "$LAKE_RESIDENT_DIR"/*.json; do
    [ -f "$f" ] || continue
    if [ "$(jq -r '.pid' "$f" 2>/dev/null)" = "$1" ]; then echo "$f"; return 0; fi
  done
  return 1
}

# records: the record files of the test's directory, one per line
records() { (cd "$LAKE_RESIDENT_DIR" && ls -- *.json 2>/dev/null) || true; }

# show: print the last build's output and line
show() {
  echo "--- output of client $RB_PID (exit $RB_EXIT)"; cat "$RB_OUT"
  echo "--- line of client $RB_PID: $(rline "$RB_PID")"
}

# check_line PID WS ARGS T0 T1 [EXIT]: client PID wrote exactly one line, which has every field of the log line with
# the values the test knows: WS (the workspace's real path), ARGS (JSON), the build's exit status (EXIT, else RB_EXIT),
# times between T0 and T1 (wall-clock ms), the builder's pid (the client's own where `local`), and no `reason` where
# `resident`. The line is never on the client's output.
check_line() {
  local pid=$1 ws=$2 args=$3 t0=$4 t1=$5 exit=${6:-$RB_EXIT} l n
  n=$( (jq -c --argjson p "$pid" 'select(.clientPid == $p and .phase != "start")' "$RLOG" 2>/dev/null || true) | wc -l)
  [ "$n" = 1 ] || fail "client $pid wrote $n end lines to $RLOG, not 1"
  l=$(rline "$pid")
  jq -e --argjson pid "$pid" --arg ws "$ws" --argjson args "$args" --argjson t0 "$t0" --argjson t1 "$t1" \
    --argjson exit "$exit" '
    (.at | type) == "number" and .at >= $t0 - 1000 and .at <= $t1 + 1000
    and .clientPid == $pid and .workspace == $ws and .args == $args
    and (.handled == "resident" or .handled == "local")
    and (.builderPid | type) == "number"
    and (if .handled == "local" then .builderPid == $pid else .builderPid != $pid end)
    and (if .handled == "resident" then .reason == null else (.reason | type) == "string" end)
    and (.newProcess | type) == "boolean" and (.reloaded | type) == "boolean"
    and (.keptModules | type) == "number" and .keptModules >= 0
    and (if .handled == "local" then .newProcess == false and .keptModules == 0 else true end)
    and .exit == $exit
    and (.ms | type) == "number" and .ms >= 0 and .ms <= $t1 - $t0 + 1000' <<<"$l" >/dev/null ||
    fail "client $pid: its line lacks a field or has a wrong value: $l"
  if [ -n "${RB_OUT:-}" ] && [ "$RB_PID" = "$pid" ]; then
    ! grep -qF '"clientPid"' "$RB_OUT" || fail "client $pid printed its log line"
  fi
}

# check_builder PID: where a resident process handled client PID's build, its builderPid is a live process with a record
check_builder() {
  local b
  if [ "$(rfield "$1" handled)" = resident ]; then
    b=$(builder_of "$1")
    record_of "$b" >/dev/null || fail "client $1: no record names its builder $b"
    kill -0 "$b" 2>/dev/null || fail "client $1: its builder $b does not run"
  fi
}

# uncovered_base: a writable directory whose real path lies under none of /home, /root, /run/user and /tmp
uncovered_base() {
  local d
  for d in /var/tmp /dev/shm; do
    [ -d "$d" ] && [ -w "$d" ] || continue
    case "$(readlink -f "$d")/" in /home/*|/root/*|/run/user/*|/tmp/*) continue ;; esac
    echo "$d"
    return 0
  done
  return 1
}

# make_other_lake DIR: DIR/bin/lake, a copy of this test's Lake (another Lake build: another file), with its prefix's
# `lib` linked beside it, where a release's `lake` finds its shared libraries
make_other_lake() {
  local exe prefix
  exe=$(readlink -f "$(command -v "$LAKE")")
  prefix=$(dirname "$(dirname "$exe")")
  mkdir -p "$1/bin"
  cp "$exe" "$1/bin/lake"
  if [ -d "$prefix/lib" ]; then ln -s "$prefix/lib" "$1/lib"; fi
  "$1/bin/lake" --version || fail "the copy of Lake at $1/bin/lake does not run"
}

# toml_pkg DIR NAME: a package NAME in DIR with one library NAME of one module
toml_pkg() {
  mkdir -p "$1"
  printf 'name = "%s"\ndefaultTargets = ["%s"]\n\n[[lean_lib]]\nname = "%s"\n' "$2" "$2" "$2" > "$1/lakefile.toml"
  printf 'module\n\n/-! A library of a workspace of `residentLog`. -/\n\npublic section\n\ndef value : Nat := 3\n' > "$1/$2.lean"
}

# The helper that reads the builder's pid of a running build
RPID=$HERE/../resident-pid.sh

# start_lines PID T0: the start lines of client PID in the log written since T0 (wall-clock ms, less 1 s), so that a
# line of an older process with the same pid in a run's shared log is not one
start_lines() {
  if [ -f "$RLOG" ]; then
    jq -c --argjson p "$1" --argjson t0 "$2" 'select(.clientPid == $p and .phase == "start" and .at >= $t0 - 1000)' "$RLOG"
  fi
}

# wait_started: waits up to 60 s for the target `slow` to start; fails (and lets it go) where it does not
wait_started() {
  for _ in $(seq 600); do
    if [ -f "$RESIDENT_LOG_STARTED" ]; then return 0; fi
    sleep 0.1
  done
  touch "$RESIDENT_LOG_GO"
  fail "the target slow did not start within 60 s"
}

# held_fail MSG: lets a held `slow` build go, then fails
held_fail() {
  touch "$RESIDENT_LOG_GO"
  fail "$@"
}

# --- resident: every field of a line of a build that a resident process handled ---

echo "# resident: the first build's line, with every field"
t0=$(now_ms); rbuild -- LogLib; t1=$(now_ms); show
test_exp "$RB_EXIT" = 0
expect_resident "$RB_PID"
check_line "$RB_PID" "$WS" '["build","LogLib"]' "$t0" "$t1"
check_builder "$RB_PID"
b1=$(builder_of "$RB_PID")
if on; then test_exp "$(rfield "$RB_PID" newProcess)" = true; fi

echo "# resident: the second build's line: the same process, which loaded nothing again"
t0=$(now_ms); rbuild -- LogLib; t1=$(now_ms); show
test_exp "$RB_EXIT" = 0
expect_resident "$RB_PID"
check_line "$RB_PID" "$WS" '["build","LogLib"]' "$t0" "$t1"
check_builder "$RB_PID"
if on; then
  test_exp "$(builder_of "$RB_PID")" = "$b1"
  test_exp "$(rfield "$RB_PID" newProcess)" = false
  test_exp "$(rfield "$RB_PID" reloaded)" = false
fi

# --- off (D5): this test sets LAKE_RESIDENT=0 on one command ---

echo "# off: a build with LAKE_RESIDENT=0 builds as today, reason off, and starts no process"
before=$(records)
t0=$(now_ms); rbuild LAKE_RESIDENT=0 -- LogLib; t1=$(now_ms); show
test_exp "$RB_EXIT" = 0
expect_local "$RB_PID" off
check_line "$RB_PID" "$WS" '["build","LogLib"]' "$t0" "$t1"
test_exp "$(records)" = "$before"
if on; then kill -0 "$b1" 2>/dev/null || fail "the process $b1 ended"; fi

# --- insideResident ---

if on; then
  echo "# insideResident: a client inside a resident process's build builds as today, reason inside-resident"
  rm -f "$RESIDENT_LOG_NESTED_PID"
  t0=$(now_ms); rbuild -- nested; t1=$(now_ms); show
  test_exp "$RB_EXIT" = 0
  expect_resident "$RB_PID"
  check_line "$RB_PID" "$WS" '["build","nested"]' "$t0" "$t1"
  test_exp "$(builder_of "$RB_PID")" = "$b1"
  inner=$(cat "$RESIDENT_LOG_NESTED_PID")
  echo "--- line of the nested client $inner: $(rline "$inner")"
  expect_local "$inner" inside-resident
  check_line "$inner" "$(cd inner && pwd -P)" "$(jq -cn --arg d "$RESIDENT_LOG_INNER" '["build","-d",$d]')" \
    "$t0" "$t1" 0
fi

# --- otherLakeBuild ---

if on; then
  echo "# otherLakeBuild: a client of another Lake build builds as today, reason other-lake-build, and leaves the process"
  toml_pkg "$WORK/other" Other
  make_other_lake "$WORK/otherlake"
  cd "$WORK/other"
  ows=$(pwd -P)
  rbuild -- Other; show
  test_exp "$RB_EXIT" = 0
  expect_resident "$RB_PID"
  bo=$(builder_of "$RB_PID")
  rec=$(record_of "$bo") || fail "no record names the builder $bo"
  rec_before=$(cat "$rec")
  # The copy runs with this shell's environment unchanged (LAKE is exported): only its Lake build differs
  RB_OUT=$(mktemp "$RBUILDS/out.XXXXXX")
  echo '$' "$WORK/otherlake/bin/lake" build Other
  t0=$(now_ms)
  "$WORK/otherlake/bin/lake" build Other >"$RB_OUT" 2>&1 &
  RB_PID=$!
  rwait "$RB_PID"
  t1=$(now_ms)
  show
  test_exp "$RB_EXIT" = 0
  expect_local "$RB_PID" other-lake-build
  check_line "$RB_PID" "$ows" '["build","Other"]' "$t0" "$t1"
  kill -0 "$bo" 2>/dev/null || fail "the process $bo of the other Lake build ended"
  test_exp "$(jq -c '.pid, .id, .keyHash' "$rec")" = "$(jq -c '.pid, .id, .keyHash' <<<"$rec_before")"
  cd "$WS"
fi

# --- podBusy ---

if on; then
  echo "# podBusy: a client of another workspace, while the one process allowed builds, builds as today, reason pod-busy"
  toml_pkg "$WORK/busy" Busy
  rm -f "$RESIDENT_LOG_GO" "$RESIDENT_LOG_STARTED"
  rbuild_bg -- slow
  slow_pid=$RB_PID slow_out=$RB_OUT
  for _ in $(seq 600); do [ -f "$RESIDENT_LOG_STARTED" ] && break; sleep 0.1; done
  [ -f "$RESIDENT_LOG_STARTED" ] || { touch "$RESIDENT_LOG_GO"; fail "the target slow did not start within 60 s"; }
  cd "$WORK/busy"
  bws=$(pwd -P)
  t0=$(now_ms); rbuild -- Busy; t1=$(now_ms); show
  cd "$WS"
  touch "$RESIDENT_LOG_GO"
  test_exp "$RB_EXIT" = 0
  expect_local "$RB_PID" pod-busy
  check_line "$RB_PID" "$bws" '["build","Busy"]' "$t0" "$t1"
  rwait "$slow_pid"
  cat "$slow_out"
  test_exp "$RB_EXIT" = 0
  expect_resident "$slow_pid"
fi

# --- startLine: the start line of a running resident build ---

echo "# startLine: while a resident process runs a build, the log holds its client's start line, which names that process"
rm -f "$RESIDENT_LOG_GO" "$RESIDENT_LOG_STARTED"
if on; then
  mark=$(log_mark)
  t0=$(now_ms)
  rbuild_bg -- slow
  sc=$RB_PID sc_out=$RB_OUT
  wait_started
  # Before the barrier opens: one start line, with the live client's start time, and no end line yet
  st=$(proc_start_time "$sc") || held_fail "the client $sc of the held build does not run"
  sl=$(start_lines "$sc" "$t0")
  echo "--- start lines of client $sc: $sl"
  [ "$(grep -c . <<<"$sl" || true)" = 1 ] || held_fail "client $sc: want one start line while its build runs"
  jq -e --argjson c "$sc" --arg st "$st" --arg ws "$WS" '
    .phase == "start" and (.at | type) == "number" and .clientPid == $c and (.clientStartTime | tostring) == $st
    and .workspace == $ws and .args == ["build", "slow"] and .handled == "resident"
    and (.builderPid | type) == "number" and .builderPid != $c and (.newProcess | type) == "boolean"
    and (has("exit") or has("ms") or has("reloaded") or has("keptModules") | not)' <<<"$sl" >/dev/null ||
    held_fail "client $sc: its start line lacks a field or has a wrong value"
  sb=$(jq -r '.builderPid' <<<"$sl")
  # Its builder is the workspace's resident process, which runs the build
  rec=$(record_of "$sb") || held_fail "no record names the start line's builder $sb"
  [ "$(jq -r '.workspace' "$rec")" = "$WS" ] || held_fail "the record of $sb names another workspace: $(cat "$rec")"
  proc_alive "$sb" || held_fail "the start line's builder $sb does not run"
  [ -z "$(rline "$sc")" ] || held_fail "client $sc wrote its end line before its build ended"
  # The helper prints the running build's process
  got=$("$RPID" "$sc" "$mark")
  [ "$got" = "$sb" ] || held_fail "resident-pid.sh $sc $mark printed $got, not the builder $sb"
  touch "$RESIDENT_LOG_GO"
  rwait "$sc"
  t1=$(now_ms)
  RB_PID=$sc RB_OUT=$sc_out
  show
  test_exp "$RB_EXIT" = 0
  expect_resident "$sc"
  check_line "$sc" "$WS" '["build","slow"]' "$t0" "$t1"
  # After the barrier: one end line with the same builder, after the start line
  test_exp "$(builder_of "$sc")" = "$sb"
  test_exp "$(jq -r --argjson p "$sc" --argjson t0 "$t0" 'select(.clientPid == $p and .at >= $t0 - 1000) | .phase // "end"' \
    "$RLOG" | tr '\n' ' ')" = "start end "
  # Once the client has exited, the helper reads its end line past the mark
  test_exp "$("$RPID" "$sc" "$mark")" = "$sb"
else
  # With the process off: the build as today writes an end line alone, and the helper prints the client's pid at once
  touch "$RESIDENT_LOG_GO"
  mark=$(log_mark)
  t0=$(now_ms); rbuild -- slow; t1=$(now_ms); show
  test_exp "$RB_EXIT" = 0
  expect_resident "$RB_PID"
  check_line "$RB_PID" "$WS" '["build","slow"]' "$t0" "$t1"
  test_exp -z "$(start_lines "$RB_PID" "$t0")"
  test_exp "$("$RPID" "$RB_PID" "$mark")" = "$RB_PID"
  test_exp "$(jq -c --arg w "$WORK/" 'select(.phase == "start" and ((.workspace // "") | startswith($w)))' "$RLOG" |
    wc -l)" = 0
fi

# --- startLinePidReuse: an older line under the same pid is never read ---

echo "# startLinePidReuse: resident-pid.sh ignores an older start line under its client's pid with another start time, and an end line before its offset"
FX=$WORK/pidreuse.log
# fx_start CLIENT START BUILDER / fx_end CLIENT BUILDER: a start line and an end line of the log's shape
fx_start() {
  jq -nc --argjson c "$1" --argjson st "$2" --argjson b "$3" --arg ws "$WS" '{phase: "start", at: 0, clientPid: $c,
    clientStartTime: $st, workspace: $ws, args: ["build"], handled: "resident", builderPid: $b, newProcess: false}'
}
fx_end() {
  jq -nc --argjson c "$1" --argjson b "$2" --arg ws "$WS" '{at: 0, clientPid: $c, workspace: $ws, args: ["build"],
    handled: "resident", builderPid: $b, reason: null, newProcess: false, reloaded: false, keptModules: 0, exit: 0,
    ms: 1}'
}
# fx_pid ARGS...: resident-pid.sh ARGS on the fixture log, with the process on (whatever the run sets)
fx_pid() { env -u LAKE_RESIDENT LAKE_RESIDENT_LOG="$FX" "$RPID" "$@"; }
# A stand-in client: a live process whose pid and start time the fixture lines name
sleep 120 &
fc=$!
fst=$(proc_start_time "$fc") || fail "the stand-in client $fc does not run"
# An older process of the same pid: another start time; its start line and its end line lie before the offset
{ fx_start "$fc" $((fst > 0 ? fst - 1 : fst + 1)) 101; fx_end "$fc" 102; } > "$FX"
off=$(LAKE_RESIDENT_LOG=$FX log_mark)
test_exp "$off" = "$(stat -c %s "$FX")"
# While the client runs, neither older line names its builder: the helper waits its bound (LAKE_RESIDENT_START_TIMEOUT
# plus 5 s) and prints the client's pid
test_exp "$(LAKE_RESIDENT_START_TIMEOUT=0 fx_pid "$fc" "$off")" = "$fc"
# Its own start line, with the live client's start time, names the builder, the newest one where two do
fx_start "$fc" "$fst" 103 >> "$FX"
fx_start "$fc" "$fst" 104 >> "$FX"
test_exp "$(fx_pid "$fc" "$off")" = 104
# Once the client has exited: no end line past the offset gives the client's pid (never the older end line's 102), and
# an end line past the offset gives its builder
kill "$fc"
wait "$fc" || true
test_exp "$(fx_pid "$fc" "$off")" = "$fc"
fx_end "$fc" 105 >> "$FX"
test_exp "$(fx_pid "$fc" "$off")" = 105
# Under LAKE_RESIDENT=0 the helper prints the client's pid, whatever the log holds
test_exp "$(LAKE_RESIDENT=0 LAKE_RESIDENT_LOG="$FX" "$RPID" "$fc" "$off")" = "$fc"

# --- startLineLocal: a build as today writes no start line ---

echo "# startLineLocal: a pod-busy build and a LAKE_RESIDENT=0 build write no start line; resident-pid.sh prints their client's pid"
if on; then
  toml_pkg "$WORK/busy2" Busy2
  rm -f "$RESIDENT_LOG_GO" "$RESIDENT_LOG_STARTED"
  rbuild_bg -- slow
  slow_pid=$RB_PID slow_out=$RB_OUT
  wait_started
  # The one process allowed runs `slow`: a client of another workspace builds as today, pod-busy
  cd "$WORK/busy2"
  bws=$(pwd -P)
  mark=$(log_mark)
  t0=$(now_ms)
  rbuild_bg -- Busy2
  bc=$RB_PID bc_out=$RB_OUT
  cd "$WS"
  # The helper ends once the client's end line comes, and prints the client's pid
  got=$("$RPID" "$bc" "$mark")
  rwait "$bc"
  t1=$(now_ms)
  RB_PID=$bc RB_OUT=$bc_out
  show
  touch "$RESIDENT_LOG_GO"
  test_exp "$got" = "$bc"
  test_exp "$RB_EXIT" = 0
  expect_local "$bc" pod-busy
  check_line "$bc" "$bws" '["build","Busy2"]' "$t0" "$t1"
  test_exp -z "$(start_lines "$bc" "$t0")"
  rwait "$slow_pid"
  cat "$slow_out"
  test_exp "$RB_EXIT" = 0
  expect_resident "$slow_pid"
fi
# LAKE_RESIDENT=0 on one command, whose build the barrier holds: the helper, under LAKE_RESIDENT=0, answers before the
# build ends, with the client's pid
rm -f "$RESIDENT_LOG_GO" "$RESIDENT_LOG_STARTED"
mark=$(log_mark)
t0=$(now_ms)
rbuild_bg LAKE_RESIDENT=0 -- slow
oc=$RB_PID oc_out=$RB_OUT
wait_started
h0=$(now_ms)
got=$(LAKE_RESIDENT=0 "$RPID" "$oc" "$mark")
h1=$(now_ms)
[ "$got" = "$oc" ] || held_fail "resident-pid.sh under LAKE_RESIDENT=0 printed $got, not the client $oc"
[ $((h1 - h0)) -lt 2000 ] || held_fail "resident-pid.sh under LAKE_RESIDENT=0 took $((h1 - h0)) ms"
kill -0 "$oc" 2>/dev/null || held_fail "the held build of client $oc ended before the helper answered"
touch "$RESIDENT_LOG_GO"
rwait "$oc"
t1=$(now_ms)
RB_PID=$oc RB_OUT=$oc_out
show
test_exp "$RB_EXIT" = 0
expect_local "$oc" off
check_line "$oc" "$WS" '["build","slow"]' "$t0" "$t1"
test_exp -z "$(start_lines "$oc" "$t0")"

# --- unreachable ---

if on; then
  echo "# unreachable: a client that reads a record of another format builds as today, reason unreachable"
  rbuild -- LogLib; show
  test_exp "$RB_EXIT" = 0
  expect_resident "$RB_PID"
  bu=$(builder_of "$RB_PID")
  rec=$(record_of "$bu") || fail "no record names the builder $bu"
  jq -c '.format = 2' "$rec" > "$rec.tmp"
  mv "$rec.tmp" "$rec"
  t0=$(now_ms); rbuild -- LogLib; t1=$(now_ms); show
  test_exp "$RB_EXIT" = 0
  expect_local "$RB_PID" unreachable
  check_line "$RB_PID" "$WS" '["build","LogLib"]' "$t0" "$t1"
  stop_residents
fi

# --- noWorkspace ---

echo "# noWorkspace: a build where no workspace loads: its line names the client's directory as the workspace"
mkdir -p "$WORK/empty"
cd "$WORK/empty"
ews=$(pwd -P)
t0=$(now_ms); rbuild --; t1=$(now_ms); show
cd "$WS"
test_exp "$RB_EXIT" != 0
check_line "$RB_PID" "$ews" '["build"]' "$t0" "$t1"
if [ "$RESIDENT_OFF" = 1 ]; then expect_local "$RB_PID" off; fi

# --- dirNotCovered ---

echo "# dirNotCovered: a LAKE_RESIDENT_DIR outside the paths the check sandbox covers: build as today, reason dir-not-covered"
base=$(uncovered_base) || fail "no writable directory outside /home, /root, /run/user and /tmp (tried /var/tmp, /dev/shm)"
UNCOVERED=$(mktemp -d "$base/lake-resident-uncovered.XXXXXX")
resident_track_dir "$UNCOVERED"
before=$(records)
t0=$(now_ms); rbuild "LAKE_RESIDENT_DIR=$UNCOVERED" -- LogLib; t1=$(now_ms); show
test_exp "$RB_EXIT" = 0
expect_local "$RB_PID" dir-not-covered
check_line "$RB_PID" "$WS" '["build","LogLib"]' "$t0" "$t1"
if ls "$UNCOVERED"/*.json >/dev/null 2>&1; then fail "a record exists in $UNCOVERED"; fi
test_exp "$(records)" = "$before"

# --- startFailed ---

echo "# startFailed: a caller with a file on descriptor 12 and LAKE_PUSH_SHELL missing: no process starts, reason start-failed"
before=$(records)
exec 12>"$WORK/fd12.txt"
t0=$(now_ms); rbuild LAKE_PUSH_SHELL=/nonexistent/resident-test-shell -- LogLib; t1=$(now_ms)
exec 12>&-
show
test_exp "$RB_EXIT" = 0
expect_local "$RB_PID" start-failed
check_line "$RB_PID" "$WS" '["build","LogLib"]' "$t0" "$t1"
# No record that was not there before (a client may stop the earlier process, whose key differs)
for r in $(records); do
  grep -qxF "$r" <<<"$before" || fail "the build that could not start a process left the record $r"
done

# --- sandbox ---

echo "# sandbox: \`lake comparator\` writes one line for each \`lake build\` it starts in its sandbox, reason sandbox"
cd "$WORK/sandbox"
sws=$(pwd -P)
"$LAKE" resolve-deps
t0=$(now_ms)
COMPARATOR_BWRAP="$HERE/../fake-bwrap.sh" "$LAKE" comparator --config config.json > "$WORK/comparator.out" 2>&1 &
cpid=$!
set +e; wait "$cpid"; crc=$?; set -e
t1=$(now_ms)
cat "$WORK/comparator.out"
test_exp "$crc" = 0
match_text 'Your solution is okay!' "$WORK/comparator.out"
launches=$(grep -cE 'UNSAFELY RUNNING exec ([^ ]*/)?lake build( |$)' "$WORK/comparator.out" || true)
test_exp "$launches" -ge 1
lines=$(jq -c --argjson p "$cpid" 'select(.clientPid == $p and .phase != "start")' "$RLOG" 2>/dev/null || true)
echo "--- lines of lake comparator $cpid:"; echo "$lines"
test_exp "$(grep -c . <<<"$lines" || true)" = "$launches"
# The outer line says `sandbox` also with the process off (the architect's decision: sandbox takes precedence over off)
while IFS= read -r l; do
  jq -e --argjson p "$cpid" --arg ws "$sws" --argjson t0 "$t0" --argjson t1 "$t1" '
    (.at | type) == "number" and .at >= $t0 - 1000 and .at <= $t1 + 1000
    and .workspace == $ws and (.args | type) == "array" and .args[0] == "build" and (.args | length) == 2
    and (.args[1] == "Challenge" or .args[1] == "Solution")
    and .handled == "local" and .reason == "sandbox"
    and (.builderPid | type) == "number" and .builderPid != $p
    and .newProcess == false and (.reloaded | type) == "boolean" and .keptModules == 0
    and .exit == 0 and (.ms | type) == "number" and .ms >= 0 and .ms <= $t1 - $t0 + 1000' <<<"$l" >/dev/null ||
    fail "lake comparator $cpid: a line lacks a field or has a wrong value: $l"
done <<<"$lines"
# Each line names a launch of its own
test_exp "$(jq -r '.builderPid' <<<"$lines" | sort -u | wc -l)" = "$launches"
cd "$WS"

# --- unwritableLog: a client that cannot append its line builds unchanged and prints nothing about it ---

echo "# unwritableLog: a log under a regular file, and /dev/full: the same output and status as with the line written"
: > "$WORK/notadir"
for bad in "$WORK/notadir/clients.log" /dev/full; do
  for target in LogLib Broken; do
    rbuild "LAKE_RESIDENT_LOG=$bad" -- "$target"; show
    bad_pid=$RB_PID bad_exit=$RB_EXIT bad_out=$RB_OUT
    # The same build with the line written, after it (in the same state: each is the first build of its process)
    rbuild -- "$target"; show
    expect_resident "$RB_PID"
    test_exp "$bad_exit" = "$RB_EXIT"
    if [ "$target" = Broken ]; then test_exp "$bad_exit" != 0; fi
    # Job times such as `(97ms)` and the positions of jobs that run at once differ between two builds of one state
    diff -u <(sed -E -e 's/\([0-9.]+m?s\)/(T)/g' -e 's/\[[0-9]+\/([0-9]+)\]/[_\/\1]/g' "$RB_OUT" | LC_ALL=C sort) \
      <(sed -E -e 's/\([0-9.]+m?s\)/(T)/g' -e 's/\[[0-9]+\/([0-9]+)\]/[_\/\1]/g' "$bad_out" | LC_ALL=C sort) ||
      fail "the client that could not write its line ($bad) printed another output"
    test_exp -z "$(rline "$bad_pid")"
  done
done

echo "# every line of the log is one JSON object"
test -f "$RLOG" || fail "no client log at $RLOG"
jq -c . "$RLOG" >/dev/null || fail "$RLOG holds a line that is not JSON"

resident_end
