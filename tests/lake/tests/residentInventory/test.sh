#!/usr/bin/env bash
source ../common.sh
source ../resident-lib.sh

./clean.sh
resident_setup
copy_to_work lakefile.toml Inventory.lean Tables.lean Compare.lean Erase.lean Tiny.lean CarryShapes.lean traces

# The same script checks all four tables, also in the run with the process off.
# No Lake build is hidden inside `lake env lean --run`.
test_cmd "$LAKE" env lean --run Inventory.lean

# The watch's inventories ("The four lists"), rule 10's and rule 9's `carryTriggers`: each case of Tables.lean runs
# alone and prints one `FAIL:` line for each field, table row, facet, global and site that fails, so that a run shows
# them all; the test fails after the last case where any failed. `carryShapes` reads the shapes of CarryShapes.lean,
# built here with the process off, so that the package's resident process starts at the build below; `keepRows` reads
# the traces of the jobs of the fixture build of traces/ (its target `facetTraces`), also with the process off.
failed=()
build LAKE_RESIDENT=0 -- CarryShapes
cat "$RB_OUT"
want_exit 0
expect_local "$RB_PID" off
build LAKE_RESIDENT=0 -- -d traces facetTraces
cat "$RB_OUT"
want_exit 0
expect_local "$RB_PID" off
for c in state buildConfig perBuildTables keepRows hardLinks checkOnly carryTriggers carryShapes; do
  test_cmd "$LAKE" env lean --run Tables.lean "$c" || failed+=("$c")
done
# Rule 10's check drops a key of a `.nil` trace whose rerun has another result, and keeps one with the kept result.
test_cmd "$LAKE" env lean --run Compare.lean || failed+=("checkCompare")
# A drain takes a key out of the build's store only while its job is the one that the store held at the build's start.
test_cmd "$LAKE" env lean --run Erase.lean || failed+=("eraseStartJobs")

# Exercise this test's own small package and the per-client log in either mode.
rbuild_bg -- Tiny
await_client "$RB_PID" 120
cat "$RB_OUT"
[ "$RB_EXIT" = 0 ] || fail "inventory package exited $RB_EXIT"
expect_resident "$RB_PID"

resident_end
[ ${#failed[@]} = 0 ] || fail "residentInventory cases ${failed[*]}"
