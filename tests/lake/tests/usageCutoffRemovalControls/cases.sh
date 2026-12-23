# The removal controls of the index keys (LINUX-4034, c-index items (1) and (7)): cases of
# ../usageCutoffCompiled/treekeys.sh run with test switches, each naming what its run must show (`tk_ctl_expect`). Each
# `sN/test.sh` runs slice N of them (`controls.sh`); `CASES` runs a chosen subset.
export SLICED_CASES="tk_rm_rule_root_hit tk_rm_shape_root_hit tk_rm_check_root_hit tk_rm_shape_check_root_hit
  tk_rm_rule_check_root_hit tk_rm_rule_shape_root_hit tk_rm_all_root_hit tk_rm_rule_simp_hit tk_rm_shape_simp_hit
  tk_rm_check_simp_hit tk_rm_shape_check_simp_hit tk_rm_rule_check_simp_hit tk_rm_rule_shape_simp_hit
  tk_rm_all_simp_hit tk_rm_rule_inst_hit tk_rm_shape_inst_hit tk_rm_check_inst_hit tk_rm_shape_check_inst_hit
  tk_rm_rule_check_inst_hit tk_rm_rule_shape_inst_hit tk_rm_all_inst_hit tk_rm_rule_inst_none_hit
  tk_rm_shape_inst_none_hit tk_rm_check_inst_none_hit tk_rm_shape_check_inst_none_hit tk_rm_rule_check_inst_none_hit
  tk_rm_rule_shape_inst_none_hit tk_rm_all_inst_none_hit tk_rm_rule_grind_hit tk_rm_shape_grind_hit
  tk_rm_check_grind_hit tk_rm_all_grind_hit tk_rm_rule_grind_seen tk_rm_all_grind_seen tk_rm_rule_grind_reinsert
  tk_rr_keyed_off tk_rr_bykey_off tk_rr_erased_off tk_rr_unfold_off tk_rr_letunfold_off tk_rm_rule_simp_conv_fwd
  tk_rm_rule_simp_conv"
export LAKE_USAGE_CUTOFF_TRACE=1
