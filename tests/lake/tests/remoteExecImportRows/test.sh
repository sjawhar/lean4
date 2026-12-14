#!/usr/bin/env bash
source ../common.sh

# Tests the import rows of a module's service request (see `ImportRows.lean`).
./clean.sh
test_run env lean --run ImportRows.lean fixture
