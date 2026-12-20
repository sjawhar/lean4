#!/usr/bin/env bash
source ../common.sh
./clean.sh

# `Chain.B` elaborates once `Chain.A` is elaborated, before `leanir` runs for `Chain.A`: the private
# file of `Chain.S`, whose IR `leanir` of `Chain.A` needs, waits for the marker that `Chain.B` writes
# while it elaborates (and fails after 60 s without it).
export SPLIT_MARKER="$PWD/b.marker"
# A private, empty Lake cache, with artifact-cache reads off: an artifact restored from a cache would
# skip the private file's wait.
export LAKE_CACHE_DIR="$PWD/.lake-cache" LAKE_ARTIFACT_CACHE=false
# Local builds only: a build service would run the `#eval`s that write and wait for the marker in its
# input root, where `SPLIT_MARKER` does not exist. An empty value turns the mode off.
export LAKE_REMOTE_EXEC=
lake_out build Chain.B
test_exp -f b.marker
# `leanir` generated the code of `Chain.B`
test_exp -s .lake/build/ir/Chain/B.c

# Cleanup
./clean.sh
