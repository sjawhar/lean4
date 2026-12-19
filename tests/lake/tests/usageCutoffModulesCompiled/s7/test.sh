#!/usr/bin/env bash
# Slice 7 of 8 of the usage-cutoff compiled-code cases (`../../usageCutoffCompiled/harness.sh`), each written as
# `module` files.
SLICE=7 SLICES=8
# decisions traced, so that a failed case shows why each module compiled
export MODULE_FIXTURES=1 LAKE_USAGE_CUTOFF_TRACE=1
source ../../usageCutoffCompiled/harness.sh
