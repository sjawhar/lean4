#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/lazy.sh
source ../remoteExecLazyReaderReplay/lib.sh

# A fetch that the service answers NOT_FOUND for the blob: the service answered, and it lost the blob (`remotetool`
# prints `code = NotFound`, which Lake reads as a lost blob, Util/RemoteExec.lean `materialize`; `code = Unavailable`
# is an outage). That answer is no outage: it must not mark the service unreachable, so later jobs of the build still
# use the service. The fetches here are a module promotion's, an object's promotion's, and the usage cutoff's decision
# fetch of a kept module's `.olean`. The fake answers the first fetch of a file whose path ends with SUFFIX that way
# (`lose SUFFIX`: FAKE_MATERIALIZE_FAIL=NOT_FOUND:SUFFIX, FAKE_MATERIALIZE_FAIL_ONCE=1), and logs an answer naming the
# digest as `missing` (`lazy_check lost`).
# Fixture: the chain plus T.S (no import) and T.D (imports T.S). In the promotion rows, T.S's request and then its
# answer wait at the fake (FAKE_INPUT_BARRIER, FAKE_ANSWER_BARRIER, FAKE_CONCURRENT) until the fake has answered the
# lost fetch (`gate`), so T.D's job starts after it; the gate's `lost` says that it did. Rows:
#   r3-promote-refetch-lost: the setting off; T.A and T.B built on the service; then T.B's `.olean` in the build
#     directory changed and its `.hash` deleted, so that its replay's descriptors do not describe it and T.C's run
#     promotes T.B. `lake build T.C T.D`, `lose /T/B.olean`, FALLBACK=fail. T.B's promotion fails (`promoting T.B:
#     materializing failed`), but the service answered every request: the end-of-build line says `lake: remote: ok`,
#     the exit code is not 75, no job says that the service did not answer, and T.D is built on the service (a run of
#     T.D, T.D's trace written).
#   r3-control-refetch-ok: the same with no lost fetch: the checks pass.
#   r3-native-promote-refetch-lost: the setting off; T.A's object built on the service (`+T.A:c.o.export`). Then
#     `lake build +T.A:dynlib T.D`, FALLBACK=fail, with FAKE_DROP_ONCE naming the object's digest, so that the link's
#     run answers that the service lacks it and Lake promotes the object past the action cache (the build's one run of
#     T.A:c.o.export), and `lose /T/A.c.o.export`: the link fails (`promoting T.A:c.o.export: materializing failed`),
#     and the rest as in r3-promote-refetch-lost.
#   r3-cutoff-decision-lost: the setting on and the usage cutoff on; T.B built on the service, its `.olean` and `.hash`
#     deleted from the build directory (the service holds it), then an unused edit of T.A, so that the cutoff would
#     keep T.B (a copy of the tree and the store keeps it after fetching the `.olean`). `lake build T.B`,
#     FALLBACK=fail, `lose /T/B.olean`: the decision's fetch of T.B's `.olean` gets that answer, and T.B compiles on the
#     service; exit 0, `lake: remote: ok`, no job says that the service did not answer.
#   r3-control-lost-path: the setting on, the chain built up to T.C, every file held; `lose /T/B.olean` for
#     `lake build T.B:olean T.D`: a held file's fetch finds the blob lost, reruns T.B and recovers: exit 0,
#     `lake: remote: ok`, T.D built on the service.

# lose SUFFIX: in this (sub)shell, the first fetch of a file ending with SUFFIX finds the blob lost
lose() { export FAKE_MATERIALIZE_FAIL="NOT_FOUND:$1" FAKE_MATERIALIZE_FAIL_ONCE=1; }
# lost_marker SUFFIX: the file that the fake makes when it answers that fetch (`fake_lean_remote.py` `once`)
lost_marker() { echo "${FAKE_CAS%/}.mfailed-${1//\//%2F}"; }

sd_tree() {
  new_chain "$1"
  printf '/-! A module whose answer the fake holds. -/\ndef s : Nat := 5\n' > "$W/$1/T/S.lean"
  printf 'import T.S\n/-! A module built after T.S. -/\ndef d : Nat := s\n' > "$W/$1/T/D.lean"
}

# gate NAME SUFFIX: holds T.S, whose request waits at the fake's input barrier and whose answer waits at its answer
# barrier (each at most 30 s, `wait_at_barrier`), until the fake has answered the lost fetch of SUFFIX; then releases
# both and writes `lost` to $W/NAME.gate. Without that answer it releases each barrier 25 s after T.S reached it, and
# writes `timeout` (also after 900 s if T.S never ran).
gate() {
  local marker p=$W/$1.barrier ready= ran= t0=$SECONDS
  marker=$(lost_marker "$2")
  while :; do
    if [ -e "$marker" ]; then echo lost > "$W/$1.gate"; break; fi
    if [ -z "$ready" ] && [ -e "$p.ready" ]; then ready=$SECONDS; fi
    if [ -n "$ready" ] && [ $((SECONDS - ready)) -ge 25 ]; then : > "$p.go"; fi
    if [ -z "$ran" ] && [ -e "$p.ran" ]; then ran=$SECONDS; fi
    if { [ -n "$ran" ] && [ $((SECONDS - ran)) -ge 25 ]; } || [ $((SECONDS - t0)) -ge 900 ]; then
      echo timeout > "$W/$1.gate"
      break
    fi
    sleep 0.1
  done
  : > "$p.go"
  : > "$p.answer"
}

# end_line LABEL: the end-of-build line `lake: remote: <state>; ...` of build LABEL
end_line() { grep -E '^lake: remote: ' "$W/$1.out" | head -n 1 || true; }

# outcome NAME LABEL TREE: the row's checks of build LABEL
outcome() {
  local name=$1 label=$2 tree=$3
  echo "INFO: $label: exit $(status_of "$label"); end line: $(end_line "$label"); gate:" \
    "$(cat "$W/$name.gate" 2> /dev/null || echo none); runs: $(run_targets "$label" | tr '\n' ' ');" \
    "materialized T/B.olean: $(materialized "$label" | grep -c 'T/B\.olean' || true); results:" \
    "$(remote_results "$label" | tr '\n' ',')"
  test_exp "$(status_of "$label")" != 75
  match_pat '^lake: remote: ok;' <(end_line "$label")
  no_match_text 'did not answer' "$W/$label.out"
  match_pat '^T\.D$' <(module_runs "$label")
  no_match_pat '^local T\.D$' <(remote_results "$label")
  test_exp -f "$tree/$OUT/D.trace"
}

promote() (
  local name=$1 ok=$2 tree=$W/$1 gpid b
  export FAKE_CAS="$W/$name-cas" LAKE_REMOTE_EXEC_LAZY=0
  sd_tree "$name"
  remote_build "$name-seed" "$tree" T.B
  b=$(remote_digest "$tree" T.B olean)
  test_exp -f "$tree/$OUT/B.olean"
  flip_last "$tree/$OUT/B.olean"
  test_cmd rm -f -- "$tree/$OUT/B.olean.hash"
  gate "$name" /T/B.olean &
  gpid=$!
  if [ "$ok" != 1 ]; then lose /T/B.olean; fi
  FAKE_CONCURRENT=1 FAKE_INPUT_BARRIER="$W/$name.barrier" FAKE_INPUT_BARRIER_TARGET=T.S \
    FAKE_ANSWER_BARRIER="$W/$name.barrier" FAKE_ANSWER_BARRIER_TARGET=T.S \
    LAKE_REMOTE_EXEC_FALLBACK=fail run_status "$name-build" remote_build "$name-build" "$tree" T.C T.D
  wait "$gpid"
  if [ "$ok" != 1 ]; then
    test_cmd_eq lost cat "$W/$name.gate"
    lazy_check lost "$W/$name-build.requests" "$b"
    match_text 'error: promoting T.B: materializing failed:' "$W/$name-build.out"
  fi
  outcome "$name" "$name-build" "$tree"
)
row r3-promote-refetch-lost promote r3-promote-refetch-lost 0
row r3-control-refetch-ok promote r3-control-refetch-ok 1

native_promote() (
  local name=r3-native-promote-refetch-lost tree=$W/r3-native-promote-refetch-lost gpid o
  export FAKE_CAS="$W/$name-cas" LAKE_REMOTE_EXEC_LAZY=0 LAKE_REMOTE_EXEC_CC="$(command -v cc)"
  if command -v ld.lld > /dev/null; then
    export LAKE_REMOTE_EXEC_PATH="$(dirname "$(command -v ld.lld)"):/usr/bin:/bin"
  fi
  sd_tree "$name"
  remote_build "$name-seed" "$tree" +T.A:c.o.export
  o=$(file_digest "$tree/.lake/build/ir/T/A.c.o.export")
  test_exp "$o" != missing
  gate "$name" /T/A.c.o.export &
  gpid=$!
  lose /T/A.c.o.export
  FAKE_DROP_ONCE="$o" FAKE_CONCURRENT=1 FAKE_INPUT_BARRIER="$W/$name.barrier" FAKE_INPUT_BARRIER_TARGET=T.S \
    FAKE_ANSWER_BARRIER="$W/$name.barrier" FAKE_ANSWER_BARRIER_TARGET=T.S LAKE_REMOTE_EXEC_FALLBACK=fail \
    run_status "$name-build" remote_build "$name-build" "$tree" +T.A:dynlib T.D
  wait "$gpid"
  test_cmd_eq lost cat "$W/$name.gate"
  test_cmd_eq 'T.A:c.o.export!' lazy_check runs "$W/$name-build.requests" CCompile
  lazy_check lost "$W/$name-build.requests" "$o"
  match_text 'error: promoting T.A:c.o.export: materializing failed:' "$W/$name-build.out"
  outcome "$name" "$name-build" "$tree"
)
row r3-native-promote-refetch-lost native_promote

cutoff_decision() (
  local name=r3-cutoff-decision-lost tree=$W/r3-cutoff-decision-lost b
  export FAKE_CAS="$W/$name-cas" LAKE_REMOTE_EXEC_LAZY=1 LAKE_USAGE_CUTOFF=1
  new_chain "$name"
  unused_edit "$tree"
  remote_build "$name-seed" "$tree" T.B
  b=$(remote_digest "$tree" T.B olean)
  test_cmd rm -f -- "$tree/$OUT/B.olean" "$tree/$OUT/B.olean.hash"
  test_exp ! -e "$tree/$OUT/B.olean"
  sed_i 's/^def unused : Nat := 0$/def unused : Nat := 1/' "$tree/T/A.lean"
  test_cmd cp -a -- "$tree" "$W/$name-keep"
  test_cmd cp -a -- "$FAKE_CAS" "$W/$name-keep-cas"
  FAKE_CAS="$W/$name-keep-cas" LAKE_CACHE_DIR="$W/$name-keep-cache" remote_build "$name-keep" "$W/$name-keep" T.B
  test_cmd_eq $'executed T.A\nkept T.B' remote_results "$name-keep"
  match_pat 'T/B[.]olean$' <(materialized "$name-keep")
  lose /T/B.olean
  LAKE_REMOTE_EXEC_FALLBACK=fail run_status "$name-build" remote_build "$name-build" "$tree" T.B
  echo "INFO: $name-build: end line: $(end_line "$name-build"); results: $(remote_results "$name-build" | tr '\n' ',')"
  lazy_check lost "$W/$name-build.requests" "$b"
  test_exp "$(status_of "$name-build")" = 0
  match_pat '^lake: remote: ok;' <(end_line "$name-build")
  no_match_text 'did not answer' "$W/$name-build.out"
  test_cmd_eq $'executed T.A\nexecuted T.B' remote_results "$name-build"
)
row r3-cutoff-decision-lost cutoff_decision

lost_path() (
  local name=r3-control-lost-path tree=$W/r3-control-lost-path b
  export FAKE_CAS="$W/$name-cas" LAKE_REMOTE_EXEC_LAZY=1
  sd_tree "$name"
  remote_build "$name-seed" "$tree" T.C
  b=$(remote_digest "$tree" T.B olean)
  test_exp ! -e "$tree/$OUT/B.olean"
  lose /T/B.olean
  LAKE_REMOTE_EXEC_FALLBACK=fail run_status "$name-build" remote_build "$name-build" "$tree" T.B:olean T.D
  lazy_check lost "$W/$name-build.requests" "$b"
  test_exp "$(status_of "$name-build")" = 0
  outcome "$name" "$name-build" "$tree"
)
row r3-control-lost-path lost_path

finish_rows
