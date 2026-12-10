#!/usr/bin/env bash
source ../common.sh
source ../resident-lib.sh

./clean.sh
resident_setup
copy_to_work lakefile.toml Inventory.lean Tables.lean Tiny.lean

# The same script checks all four tables, also in the run with the process off.
# No Lake build is hidden inside `lake env lean --run`.
test_cmd "$LAKE" env lean --run Inventory.lean

# The watch's inventories ("The four lists"): each case of Tables.lean runs alone and prints one `FAIL:` line for each
# field, table row, facet and site that fails, so that a run shows them all; the test fails after the last case where
# any failed.
failed=()
for c in buildConfig perBuildTables keepRows hardLinks; do
  test_cmd "$LAKE" env lean --run Tables.lean "$c" || failed+=("$c")
done

# Exercise this test's own small package and the per-client log in either mode.
rbuild_bg -- Tiny
await_client "$RB_PID" 120
cat "$RB_OUT"
[ "$RB_EXIT" = 0 ] || fail "inventory package exited $RB_EXIT"
expect_resident "$RB_PID"

resident_end
[ ${#failed[@]} = 0 ] || fail "residentInventory cases ${failed[*]}"
