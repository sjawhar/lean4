#!/usr/bin/env bash
source ../../common.sh
export LEAN_ABORT_ON_PANIC=1 LAKE_RESIDENT=0

test_out "store life API (row22KeptOwn): 7 checks, 0 failed" -d .. script run lifeApiRow22
no_match_text "FAIL" produced.out
