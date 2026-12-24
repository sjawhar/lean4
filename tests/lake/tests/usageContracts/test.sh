#!/usr/bin/env bash
source ../common.sh

# The decision's records (COMPILE, ENTRY, DECISION) parse and print back byte for byte; the compile identity holds
# exactly the module's own inputs; a decide-level pair shows that a compile that read the githash compiles when only
# the githash changes, and its twin keeps (see `Test.lean`).
test_run env lean --run Test.lean
