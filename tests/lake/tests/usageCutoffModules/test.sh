#!/usr/bin/env bash
# The usage cutoff for `module` files: the cases of ../usageCutoffCompiled/modules.sh (the design's T1-T15, T18-T20
# and T23; T21 and T22 are in ../usageCutoffModulesCache). The split-module cases T16 and T17 need split files, which
# the base of this tree does not have.
export LAKE_USAGE_CUTOFF_TRACE=1
source ../usageCutoffCompiled/modules.sh
export CASES=${CASES:-$md_cases}
source ../usageCutoffCompiled/harness.sh
