#!/usr/bin/env bash
source ../../common.sh
export LEAN_ABORT_ON_PANIC=1

mkdir -p work/lean/Lake/Build
# Use the package-less module root so the fixture and table share one C link.
test_cmd lean -R ../../../../../src/lake \
  -o work/lean/Lake/Build/ReservationTable.olean -c work/ReservationTable.c \
  ../../../../../src/lake/Lake/Build/ReservationTable.lean
export LEAN_PATH="$PWD/work/lean${LEAN_PATH:+:$LEAN_PATH}"
test_cmd lean -o work/FetchKeptIntermediate.olean -c work/FetchKeptIntermediate.c FetchKeptIntermediate.lean
test_cmd leanc -O3 -o work/fetch-kept-intermediate work/FetchKeptIntermediate.c work/ReservationTable.c
test_cmd_out 'fetchKeptIntermediate: passed' work/fetch-kept-intermediate
