#!/usr/bin/env bash
harness_start_ms=$(date +%s%3N)
phase=setup

finish() {
  local rc=$?
  printf 'routeloop-harness-terminal phase=%s exitCode=%s completion=see-routeloop-terminal scope=single-case-candidate-loop-qualification whole-issue-pass=false\n' "$phase" "$rc"
}
trap finish EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
source ../../common.sh

run_phase() {
  local label=$1
  shift
  local began ended rc
  phase=$label
  began=$(date +%s%3N)
  printf 'routeloop-harness-phase-start phase=%s wallMs=%s\n' "$phase" "$began"
  if test_cmd "$@"; then rc=0; else rc=$?; fi
  ended=$(date +%s%3N)
  printf 'routeloop-harness-phase-end phase=%s exitCode=%s elapsedWallMs=%s\n' "$phase" "$rc" "$((ended - began))"
  if [ "$rc" -ne 0 ]; then exit "$rc"; fi
}

printf 'routeloop-harness-start scope=single-case-candidate-loop-qualification wallMs=%s\n' "$harness_start_ms"
printf 'routeloop-input-sha256\n'
sha256sum Test.lean test.sh ../../../../../src/lake/Lake/Build/ReservationTable.lean
mkdir -p work/lean/Lake/Build
# Use the package-less module root so this Test copy and RT share one C link.
run_phase compile-runtime lean -R ../../../../../src/lake \
  -o work/lean/Lake/Build/ReservationTable.olean -c work/ReservationTable.c \
  ../../../../../src/lake/Lake/Build/ReservationTable.lean
export LEAN_PATH="$PWD/work/lean${LEAN_PATH:+:$LEAN_PATH}"
run_phase compile-routeloop-test lean -o work/Test.olean -c work/Test.c Test.lean
run_phase link-routeloop-test leanc -O3 -o work/routeloop work/Test.c work/ReservationTable.c
printf 'routeloop-harness-storage TMPDIR=%s\n' "$TMPDIR"
run_phase report-temp-storage df -B1 --output=source,fstype,size,used,avail,target "$TMPDIR"
executable_start_ms=$(date +%s%3N)
printf 'routeloop-harness-executable-start wallMs=%s setupCompileLinkElapsedWallMs=%s\n' \
  "$executable_start_ms" "$((executable_start_ms - harness_start_ms))"
run_phase routeloop-executable work/routeloop
phase=finished
