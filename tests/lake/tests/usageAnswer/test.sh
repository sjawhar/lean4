#!/usr/bin/env bash
source ../common.sh

# Lake's answers from contribution records (C1, R1-R6), per question kind and view, over synthetic records
# (`Test.lean`); the `index` answers of S5a (`Index.lean`); `decide`'s rules on a synthetic workspace and store, the
# githash pair among them (`Decide.lean`); and the decisions of `usageDecide`'s rows as inputs of `decide` (`Rows.lean`).
test_run env lean --run Test.lean
test_run env lean --run Index.lean
test_run env lean --run Decide.lean
test_run env lean --run Rows.lean
