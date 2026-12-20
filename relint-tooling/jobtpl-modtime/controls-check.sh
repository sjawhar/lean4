#!/usr/bin/env bash
# controls-check.sh FILE POSITIVE...: for each control line of FILE (controls.sh's output: NAME COMMIT RUN_DIR TESTS
# CASES...), waits for its Job (follow.sh), fetches its results and prints:
#   NAME HOLDS    every named case passes in a POSITIVE run (a cases.txt or a run directory, of the same source
#                 without the mutation) and fails in the control's run
#   NAME BLIND    a named case passes in the control's run too
#   NAME INVALID  a named case does not pass in any POSITIVE run, so its failure under the mutation shows nothing
#   NAME UNKNOWN  a named case has no result (the build or the test did not run it)
# A case's result in a run directory is its line `SUITE CASE NAME: PASS|FAIL` in result/cases.txt (the harness
# suites), or else, for a suite that prints `=== NAME` per case and `FAILURE: NAME: ...` for a failing one (as
# usageCutoffRefusals does), FAIL if such a line follows, PASS if none does and the suite finished (its .rc exists).
set -uo pipefail
J=$(cd "$(dirname "$0")" && pwd)
file=$1
shift

# case_result RESULT_DIR CASE: prints PASS, FAIL or nothing
case_result() {
  local r=$1 c=$2 line log
  line=$(grep -hE " CASE $c: " "$r/cases.txt" 2>/dev/null | head -1)
  case $line in
    *": FAIL"*) echo FAIL; return ;;
    *": PASS"*|*": XPASS"*) echo PASS; return ;;
  esac
  # a CTest case (a test file's path): its `Test #N: CASE ... Passed` or `***Failed` line in a ctest log
  for log in "$r"/ctest-regex.log "$r"/full-suite.log; do
    [ -f "$log" ] || continue
    if grep -qE "Test +#[0-9]+: $c [. ]*\*\*\*Failed" "$log"; then echo FAIL; return; fi
    if grep -qE "Test +#[0-9]+: $c [. ]*Passed" "$log"; then echo PASS; return; fi
  done
  for log in "$r"/test-*.log; do
    [ -f "$log" ] && grep -qxF "=== $c" "$log" || continue
    if grep -qF "FAILURE: $c: " "$log"; then echo FAIL
    elif [ -f "$log.rc" ]; then echo PASS; fi
    return
  done
  # a whole Lake test directory without cases (its name, as TESTS lists it): its exit status
  local rc="$r/test-${c//\//_}.log.rc"
  if [ -f "$rc" ]; then
    if [ "$(cat "$rc")" = 0 ]; then echo PASS; else echo FAIL; fi
  fi
}

positive_files=() positive_dirs=()
for p in "$@"; do
  if [ -d "$p" ]; then positive_dirs+=("$p/result"); else positive_files+=("$p"); fi
done
[ $(( ${#positive_files[@]} + ${#positive_dirs[@]} )) -gt 0 ] || {
  echo "controls-check.sh: name at least one positive run" >&2; exit 2; }
while read -r name _commit run _tests cases; do
  [ -d "$run" ] || continue
  [ -f "$run/result/cases.txt" ] || { "$J/follow.sh" "$run" > "$run/follow.out" 2>&1; "$J/fetch.sh" "$run" > /dev/null 2>&1; }
  passed=() missing=() invalid=()
  for c in $cases; do
    ok=false
    [ ${#positive_files[@]} -gt 0 ] && grep -qhE " CASE $c: PASS" "${positive_files[@]}" 2>/dev/null && ok=true
    for d in "${positive_dirs[@]}"; do [ "$(case_result "$d" "$c")" = PASS ] && ok=true; done
    $ok || invalid+=("$c")
    case $(case_result "$run/result" "$c") in
      FAIL) ;;
      PASS) passed+=("$c") ;;
      *) missing+=("$c") ;;
    esac
  done
  if [ ${#invalid[@]} -gt 0 ]; then echo "$name INVALID not passing without the mutation: ${invalid[*]} ($run)"
  elif [ ${#missing[@]} -gt 0 ]; then echo "$name UNKNOWN no result for: ${missing[*]} ($run)"
  elif [ ${#passed[@]} -gt 0 ]; then echo "$name BLIND passed: ${passed[*]} ($run)"
  else echo "$name HOLDS ($run)"; fi
done < "$file"
