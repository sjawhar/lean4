#!/usr/bin/env bash
# A bounded search's time stop counts from here, where the test's timeout starts, not from after the compile.
export STORE_ONCE_MODEL_TEST_START_MS="$(date +%s%3N)"
source ../common.sh

mkdir -p work/lean/Lake/Build
# Compile `ReservationTable.lean` with the same package-less root that `Test.lean` imports so
# source-mode `lake build` (which mangles `Lake.*` with the `lake` package prefix) and standalone
# archive mode share one C link without needing `liblake_Lake.so` or a second runtime.
test_cmd lean -R ../../../../src/lake \
  -o work/lean/Lake/Build/ReservationTable.olean -c work/ReservationTable.c \
  ../../../../src/lake/Lake/Build/ReservationTable.lean
export LEAN_PATH="$PWD/work/lean${LEAN_PATH:+:$LEAN_PATH}"
test_cmd lean -o work/Test.olean -c work/Test.c Test.lean
test_cmd leanc -O3 -o work/model work/Test.c work/ReservationTable.c
test_cmd_fails env STORE_ONCE_MODEL_TASKS=0 work/model
test_cmd work/model
