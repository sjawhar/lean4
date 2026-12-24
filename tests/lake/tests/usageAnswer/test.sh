#!/usr/bin/env bash
source ../common.sh

# Lake's answers from contribution records (C1, R1-R5), per question kind, over synthetic records (`Test.lean`), and
# `decide`'s rules on a synthetic workspace and store, the githash pair among them (`Decide.lean`).
test_run env lean --run Test.lean
test_run env lean --run Decide.lean
