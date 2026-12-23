#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh

# LINUX-2693: the compile's part of the usage key (`usekey.part`) that a service compile writes is a record, not an
# output. When Lake cannot fetch it, or fetches bytes other than the ones the service's record names, the module gets no
# key: its outputs and its trace stand, its pack holds no key and no binding is written, and the build goes on (exit 0),
# as when the record names no part. The key's importer views, which come with the outputs of a module that had outputs
# before, are a record too: when Lake cannot fetch them, the pack names them by their digest, as when they stay with the
# service. A failed fetch of an output (the `.olean`) still fails the build.
#
# The package: T.A (no import), T.B (imports T.A). A seed tree builds every action, so that the service's action cache
# holds them; each case builds a fresh tree from nothing, every action found in the cache, with one fault:
#   honest     none: T.B gets its key (its pack holds part k)
#   short      the fetch of T.B's part writes 23 bytes and fails (FAKE_MATERIALIZE_SHORT, the native bridge's short
#              read)
#   fail       the fetch of T.B's part fails and writes nothing (FAKE_MATERIALIZE_FAIL)
#   mismatch   the service's record names other bytes for T.B's part than the ones it holds (FAKE_WRONG_OUTPUT_DIGEST)
#   views      after an edit of T.A, T.A compiles over its outputs, so its views come with them, and their fetch is
#              short: T.A keeps its key and its pack names the views by their digest
#   olean      the control: the fetch of T.B's `.olean` is short: the build fails
# Each case runs to its end, and the test fails if any case failed.
: "${CASES=honest short fail mismatch views olean}"
want() { case " $CASES " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }
make_two() {
  make_pkg "$1"
  write_a "$1"
  printf 'import T.A\n/-! A plain user of `a`. -/\ndef b : Nat := a + 1\n' > "$1/T/B.lean"
}

make_two "$W/seed"
remote_build seed "$W/seed" T.B
test_cmd_eq $'executed T.A\nexecuted T.B' remote_results seed

# keyless TREE: T.B's outputs and its trace stand, its trace holds the service's record, its pack holds no key, and no
# binding and no part file are left; T.A, whose part was fetched, has its key
keyless() {
  local lib=$1/$OUT
  test_cmd cmp "$W/seed/$OUT/B.olean" "$lib/B.olean"
  test_cmd "$PYTHON" -c 'import json, sys; assert "remote" in json.load(open(sys.argv[1]))' "$lib/B.trace"
  test_exp -f "$lib/B.usepack"
  test_cmd_fails usepack_has "$lib/B.usepack" k
  test_exp ! -e "$lib/B.usekey"
  test_exp ! -e "$lib/B.usebind"
  test_exp ! -e "$lib/B.usekey.part"
  test_cmd usepack_has "$lib/A.usepack" k
}

failed=
case_honest() {
  make_two "$W/honest"
  remote_build honest "$W/honest" T.B
  test_cmd_eq $'cached T.A\ncached T.B' remote_results honest
  test_cmd usepack_has "$W/honest/$OUT/B.usepack" k
}
case_short() {
  make_two "$W/short"
  FAKE_MATERIALIZE_SHORT=T/B.usekey.part remote_build short "$W/short" -v T.B
  test_cmd_eq $'cached T.A\ncached T.B' remote_results short
  match_text "short read" "$W/short.out"
  keyless "$W/short"
}
case_fail() {
  make_two "$W/fail"
  FAKE_MATERIALIZE_FAIL=INTERNAL:T/B.usekey.part remote_build fail "$W/fail" -v T.B
  test_cmd_eq $'cached T.A\ncached T.B' remote_results fail
  keyless "$W/fail"
}
case_mismatch() {
  make_two "$W/mismatch"
  FAKE_WRONG_OUTPUT_DIGEST=T.B:part remote_build mismatch "$W/mismatch" T.B
  test_cmd_eq $'cached T.A\ncached T.B' remote_results mismatch
  keyless "$W/mismatch"
}
case_views() {
  make_two "$W/views"
  remote_build views-0 "$W/views" T.B
  unused_edit "$W/views"
  FAKE_MATERIALIZE_SHORT=T/A.usekey.views remote_build views "$W/views" -v T.B
  test_cmd_eq 'executed T.A' remote_results views executed
  match_text "short read" "$W/views.out"
  test_cmd usepack_has "$W/views/$OUT/A.usepack" k
  test_exp ! -e "$W/views/$OUT/A.usekey.views"
  test_cmd_eq "$(recorded "$W/views/$OUT/A" usekey.views)" usepack_ref "$W/views/$OUT/A.usepack" w
}
case_olean() {
  make_two "$W/olean"
  if FAKE_MATERIALIZE_SHORT=T/B.olean remote_build olean "$W/olean" T.B; then
    echo "FAILURE: the build succeeded with a short .olean"
    return 1
  fi
  match_text "short read" "$W/olean.out"
  match_text "materializing" "$W/olean.out"
}
# recorded STEM EXT: the digest of the module's record EXT in its trace's service record
recorded() {
  "$PYTHON" -c 'import json, sys; print(json.load(open(sys.argv[1]))["remote"]["outputs"][sys.argv[2]]["digest"])' \
    "$1.trace" "$2"
}

for c in honest short fail mismatch views olean; do
  want "$c" || continue
  echo "=== case $c"
  # an asynchronous subshell, so that `set -e` stops the case at its first failure (it does not hold in a subshell
  # that an `if` or `||` tests)
  ( "case_$c" ) &
  if wait $!; then echo "CASE $c: PASS"; else echo "CASE $c: FAIL"; failed="$failed $c"; fi
done
if [ -n "$failed" ]; then
  echo "FAILURE: cases failed:$failed"
  exit 1
fi
