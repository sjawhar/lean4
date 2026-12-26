#!/usr/bin/env bash
# Slice 1 of 4 of the stored toolchain index's rows (README.md, `../rows.sh`): verify, and answers equal with and
# without the stored index.
SLICE_CASES="cold mapped_unhashed equal_verify equal_decisions equal_probe"
source ../rows.sh
