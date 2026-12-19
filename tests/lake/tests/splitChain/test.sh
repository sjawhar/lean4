#!/usr/bin/env bash
source ../common.sh
./clean.sh

# `Chain.B` elaborates once `Chain.A` is elaborated, before `leanir` runs for `Chain.A`: the private
# file of `Chain.S`, whose IR `leanir` of `Chain.A` needs, waits for the marker that `Chain.B` writes
# while it elaborates (and fails after 60 s without it).
export SPLIT_MARKER="$PWD/b.marker"
lake_out build Chain.B
test_exp -f b.marker
# `leanir` generated the code of `Chain.B`
test_exp -s .lake/build/ir/Chain/B.c

# Cleanup
./clean.sh
