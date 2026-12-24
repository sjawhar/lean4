#!/usr/bin/env bash
# The running simp set's seal cases of ../usageCutoffTreeKeys (LINUX-4034's seal), each written as `module` files.
: "${CASES:=tk_seal_whole_ctx tk_seal_whole_get tk_seal_keyed_hit tk_seal_keyed_miss tk_seal_noread_keep
  tk_seal_name_unfold tk_seal_local tk_seal_let tk_seal_at_h tk_seal_simp_all}"
export CASES MODULE_FIXTURES=1
source ../usageCutoffTreeKeys/cases.sh
source ../usageCutoffCompiled/harness.sh
