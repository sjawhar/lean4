#!/usr/bin/env bash
# Slice 4 of 4 of the stored toolchain index's rows (README.md, `../rows.sh`): other toolchains, and the warm store's
# cost. `CASES=cost_r24` with TCI_BASELINE compares the cost with r24's Lake.
SLICE_CASES="digest projection moved cost"
source ../rows.sh
