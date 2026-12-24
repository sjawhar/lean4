#!/usr/bin/env bash
source ../common.sh

# Lake's answers from contribution records (C1, R1-R5), per question kind, over synthetic records (see `Test.lean`).
test_run env lean --run Test.lean
