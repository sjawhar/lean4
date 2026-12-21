#!/usr/bin/env bash
# Index keys (LINUX-4034, Key 2 of LINUX-2693's finer keys): a module that reads the simp set by key compiles again only
# when an entry that one of its queries could return on the tree it ran on changed (cases in
# ../usageCutoffCompiled/treekeys.sh).
export CASES=${CASES:-"tk_root_hit tk_root_hit_pre tk_root_simponly tk_root_simproc"}
export LAKE_USAGE_CUTOFF_TRACE=1
source ../usageCutoffCompiled/harness.sh
