#!/usr/bin/env bash
# Slice 3 of 4 of the stored toolchain index's rows (README.md, `../rows.sh`): stamps, builds at once, the write rule.
SLICE_CASES="stamp_rewrite stamp_fresh concurrent_one concurrent_two write_rule"
source ../rows.sh
