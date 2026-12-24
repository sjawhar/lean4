#!/usr/bin/env bash
source ../common.sh
export LEAN_ABORT_ON_PANIC=1 LAKE_RESIDENT=0

./clean.sh
# The script drives the store's runtime inside the Lake under test (see `lakefile.lean`); the exact
# count keeps a dropped check from passing unseen.
test_out "store life API: 59 checks, 0 failed" script run lifeApi
no_match_text "FAIL" produced.out
