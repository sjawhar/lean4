#!/usr/bin/env bash
source ../common.sh

# The decision's records (COMPILE, ENTRY, DECISION) parse and print back byte for byte, and the compile identity holds
# exactly the module's own inputs (see `Test.lean`). `decide`'s rules, the githash pair among them, are checked in
# `usageAnswer/Decide.lean`.
test_run env lean --run Test.lean
