#!/usr/bin/env bash
source ../common.sh

mkdir -p work/lean/Lake/Build
# The package-less compile of the store's module that `storeOnceModel` uses, so the test binary
# links without `liblake_Lake.so` in both source and archive mode.
test_cmd lean -R ../../../../src/lake \
  -o work/lean/Lake/Build/ReservationTable.olean -c work/ReservationTable.c \
  ../../../../src/lake/Lake/Build/ReservationTable.lean
export LEAN_PATH="$PWD/work/lean${LEAN_PATH:+:$LEAN_PATH}"
test_cmd lean -o work/Test.olean -c work/Test.c Test.lean
test_cmd leanc -O3 -o work/names work/Test.c work/ReservationTable.c
test_cmd_out ' tables, 0 failed' work/names
match_text ' controls, 0 did not fail' produced.out
match_text 'control holder-order on held-joining-key: EXPECTED FAILURE: named [0, 2, 1, 0],' produced.out
match_text 'control drop-repeats on repeat-one: EXPECTED FAILURE: named [3, 2, 1, 0, 3],' produced.out
match_text 'control loop-cut on repeat-one: EXPECTED FAILURE: named [3, 2, 3],' produced.out
