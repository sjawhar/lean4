#!/usr/bin/env bash
# Index keys (LINUX-2693 Key 2): a module that reads the simp set, grind's theorems or the instance table by key compiles
# again only when an entry its queries could return, or a name it asked about, changed (cases in
# ../usageCutoffCompiled/treekeys.sh).
export CASES=${CASES:-"tk_simp_hit tk_simp_other tk_struct_other tk_simp_lit tk_simp_noindex tk_simp_prio
  tk_simp_rev tk_simp_unrev tk_simp_deep tk_simp_alias tk_simp_eta tk_simp_proj tk_simp_prefix
  tk_scope_active tk_scope_inactive tk_simp_unfold tk_simp_rfl tk_simproc_code tk_simp_listed tk_simp_other:cache
  tk_simp_direct tk_simp_local_erase tk_scope_marker tk_simp_shape tk_simp_insert_other tk_simp_insert_hit
  tk_grind_hit tk_grind_other tk_grind_struct tk_grind_cases tk_grind_erase
  tk_inst_hit tk_inst_star tk_inst_prio tk_inst_cache tk_inst_other tk_inst_fvar tk_inst_default"}
export LAKE_USAGE_CUTOFF_TRACE=1
source ../usageCutoffCompiled/harness.sh
