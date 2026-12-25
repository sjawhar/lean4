#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/lazy.sh
source ../remoteExecLazyReaderReplay/lib.sh

# A refetch that the service answers UNAVAILABLE with `missing` naming the blob: the service answered, and it lost the
# blob. That answer is no outage: it must not mark the service unreachable, so later jobs of the build still use the
# service, under LAKE_REMOTE_EXEC_FALLBACK=fail and under `local`. The refetches here are checkServiceOutputs' in a
# module promotion and NativeAction.promote's in an object's promotion (the decision reads a module's records, which
# Lake fetches in every mode, never its `.olean`). The service is the fake through fake_wrap.py: REVIEW_LOSE=SUFFIX
# corrupts the first materialize of
# a file whose path ends with SUFFIX and answers every later one as a service that lost the blob.
# Fixture: the chain plus T.S (no import) and T.D (imports T.S). In the promotion rows, T.S's answer waits
# (FAKE_ANSWER_BARRIER, FAKE_CONCURRENT) until the fake has answered the refetch (or 25 s), so T.D's job starts after
# it. Rows:
#   r3-promote-refetch-lost: the setting off; T.A and T.B built on the service; then T.B's `.olean` in the build
#     directory changed and its `.hash` deleted, so that its replay's descriptors do not describe it and T.C's run
#     promotes T.B. `lake build T.C T.D`, REVIEW_LOSE=/T/B.olean, FALLBACK=fail. T.B's promotion fails (its integrity
#     error), but the service answered every request: the end-of-build line says `lake: remote: ok`, the exit code is
#     not 75, no job says that the service did not answer, and T.D is built on the service (a run of T.D, T.D's trace
#     written).
#   r3-promote-refetch-lost-local: the same with FALLBACK=local; T.D is not compiled on this machine (no `local` line).
#   r3-control-refetch-ok: the same with REVIEW_LOSE_REFETCH_OK=1 (the refetch gets the bytes): the checks pass.
#   r3-native-promote-refetch-lost: the setting off; T.A's object built on the service (`+T.A:c.o.export`). Then
#     `lake build +T.A:dynlib T.D`, FALLBACK=fail, with FAKE_DROP_ONCE naming the object's digest, so that the link's
#     run answers that the service lacks it and Lake promotes the object past the action cache (the build's one run of
#     T.A:c.o.export), and REVIEW_LOSE=/T/A.c.o.export: the link fails (the object's integrity error), and the rest as
#     in r3-promote-refetch-lost.
#   r3-control-lost-path: the setting on, the chain built up to T.C, every file held; FAKE_MATERIALIZE_FAIL=UNAVAILABLE:
#     /T/B.olean once (the same answer) for `lake build T.B:olean T.D`: a held file's fetch passes the digests as `lost`,
#     reruns T.B and recovers: exit 0, `lake: remote: ok`, T.D built on the service.
export LAKE_REMOTE_EXEC_CLIENT="$HERE/fake_wrap.py"

sd_tree() {
  new_chain "$1"
  printf '/-! A module whose answer the fake holds. -/\ndef s : Nat := 5\n' > "$W/$1/T/S.lean"
  printf 'import T.S\n/-! A module built after T.S. -/\ndef d : Nat := s\n' > "$W/$1/T/D.lean"
}

# gate NAME: releases T.S's answer once the fake answered the refetch of T.B's `.olean` (or after 25 s)
gate() {
  local i
  for i in $(seq 1 250); do
    if [ -e "$FAKE_CAS.review-lost" ]; then echo lost > "$W/$1.gate"; break; fi
    sleep 0.1
  done
  [ -e "$W/$1.gate" ] || echo timeout > "$W/$1.gate"
  : > "$W/$1.barrier.answer"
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
  local name=$1 ok=$2 fallback=$3 tree=$W/$1 gpid b
  export FAKE_CAS="$W/$name-cas" LAKE_REMOTE_EXEC_LAZY=0
  sd_tree "$name"
  remote_build "$name-seed" "$tree" T.B
  b=$(remote_digest "$tree" T.B olean)
  test_exp -f "$tree/$OUT/B.olean"
  flip_last "$tree/$OUT/B.olean"
  test_cmd rm -f -- "$tree/$OUT/B.olean.hash"
  gate "$name" &
  gpid=$!
  REVIEW_LOSE=/T/B.olean REVIEW_LOSE_REFETCH_OK=$ok FAKE_CONCURRENT=1 FAKE_ANSWER_BARRIER="$W/$name.barrier" \
    FAKE_ANSWER_BARRIER_TARGET=T.S LAKE_REMOTE_EXEC_FALLBACK=$fallback run_status "$name-build" \
    remote_build "$name-build" "$tree" T.C T.D
  wait "$gpid"
  if [ "$ok" != 1 ]; then
    test_cmd_eq lost cat "$W/$name.gate"
    lazy_check lost "$W/$name-build.requests" "$b"
  fi
  outcome "$name" "$name-build" "$tree"
)
row r3-promote-refetch-lost promote r3-promote-refetch-lost 0 fail
row r3-promote-refetch-lost-local promote r3-promote-refetch-lost-local 0 local
row r3-control-refetch-ok promote r3-control-refetch-ok 1 fail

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
  gate "$name" &
  gpid=$!
  REVIEW_LOSE=/T/A.c.o.export FAKE_DROP_ONCE="$o" FAKE_CONCURRENT=1 FAKE_ANSWER_BARRIER="$W/$name.barrier" \
    FAKE_ANSWER_BARRIER_TARGET=T.S LAKE_REMOTE_EXEC_FALLBACK=fail run_status "$name-build" \
    remote_build "$name-build" "$tree" +T.A:dynlib T.D
  wait "$gpid"
  test_cmd_eq lost cat "$W/$name.gate"
  test_cmd_eq 'T.A:c.o.export!' lazy_check runs "$W/$name-build.requests" CCompile
  lazy_check lost "$W/$name-build.requests" "$o"
  match_text 'Lake could not fetch them again from the build service' "$W/$name-build.out"
  outcome "$name" "$name-build" "$tree"
)
row r3-native-promote-refetch-lost native_promote

lost_path() (
  local name=r3-control-lost-path tree=$W/r3-control-lost-path b
  export FAKE_CAS="$W/$name-cas" LAKE_REMOTE_EXEC_LAZY=1
  sd_tree "$name"
  remote_build "$name-seed" "$tree" T.C
  b=$(remote_digest "$tree" T.B olean)
  test_exp ! -e "$tree/$OUT/B.olean"
  FAKE_MATERIALIZE_FAIL=UNAVAILABLE:/T/B.olean FAKE_MATERIALIZE_FAIL_ONCE=1 LAKE_REMOTE_EXEC_FALLBACK=fail \
    run_status "$name-build" remote_build "$name-build" "$tree" T.B:olean T.D
  lazy_check lost "$W/$name-build.requests" "$b"
  test_exp "$(status_of "$name-build")" = 0
  outcome "$name" "$name-build" "$tree"
)
row r3-control-lost-path lost_path

finish_rows
