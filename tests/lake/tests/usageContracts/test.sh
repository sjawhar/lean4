#!/usr/bin/env bash
source ../common.sh

# The decision's records (COMPILE, ENTRY, DECISION) parse and print back byte for byte, and the compile identity holds
# exactly the module's own inputs (`Test.lean`); `decide`'s steps each give their rule on a synthetic workspace and
# store (`Decide.lean`).
test_run env lean --run Test.lean
test_run env lean --run Decide.lean
