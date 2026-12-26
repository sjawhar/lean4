#!/usr/bin/env bash
source ../../common.sh
export LEAN_ABORT_ON_PANIC=1

mkdir -p work/lean/Lake/Build
# Use the package-less module root so the fixture and table share one C link.
date -u '+row8 ReservationTable lean before %Y-%m-%dT%H:%M:%S.%3NZ'
test_cmd lean -R ../../../../../src/lake \
  -o work/lean/Lake/Build/ReservationTable.olean -c work/ReservationTable.c \
  ../../../../../src/lake/Lake/Build/ReservationTable.lean
date -u '+row8 ReservationTable lean after %Y-%m-%dT%H:%M:%S.%3NZ'
export LEAN_PATH="$PWD/work/lean${LEAN_PATH:+:$LEAN_PATH}"
date -u '+row8 fixture lean before %Y-%m-%dT%H:%M:%S.%3NZ'
test_cmd lean -o work/FetchKeptIntermediate.olean -c work/FetchKeptIntermediate.c FetchKeptIntermediate.lean
date -u '+row8 fixture lean after %Y-%m-%dT%H:%M:%S.%3NZ'
stat -c '%s %n' work/FetchKeptIntermediate.c work/ReservationTable.c
date -u '+row8 fixture C before %Y-%m-%dT%H:%M:%S.%3NZ'
test_cmd leanc -v -O0 -c -o work/FetchKeptIntermediate.o work/FetchKeptIntermediate.c
date -u '+row8 fixture C after %Y-%m-%dT%H:%M:%S.%3NZ'
stat -c '%s %n' work/FetchKeptIntermediate.o
date -u '+row8 ReservationTable C before %Y-%m-%dT%H:%M:%S.%3NZ'
test_cmd leanc -v -O0 -c -o work/ReservationTable.o work/ReservationTable.c
date -u '+row8 ReservationTable C after %Y-%m-%dT%H:%M:%S.%3NZ'
stat -c '%s %n' work/ReservationTable.o
date -u '+row8 native link before %Y-%m-%dT%H:%M:%S.%3NZ'
test_cmd leanc -v -O0 -o work/fetch-kept-intermediate work/FetchKeptIntermediate.o work/ReservationTable.o
date -u '+row8 native link after %Y-%m-%dT%H:%M:%S.%3NZ'
date -u '+row8 executable before %Y-%m-%dT%H:%M:%S.%3NZ'
test_cmd_out 'fetchKeptIntermediate: passed' work/fetch-kept-intermediate
date -u '+row8 executable after %Y-%m-%dT%H:%M:%S.%3NZ'
