# The cases of the `index` questions (S5a of LINUX-2693, C1 row 8), carried from LINUX-4034's index keys: a module that
# reads the simp set, the simprocs, grind's theorems or the instance table by key compiles again only when the answer of
# a retrieval, name or symbol it asked changed (cases in ../usageCutoffCompiled/treekeys.sh). Each `sN/test.sh` runs
# slice N of them (every `SLICES`-th case from the Nth); `CASES` runs a chosen subset, and `TREEKEYS_BASE=1` runs them in
# base mode (each keep case expects B compiled, as on a toolchain without the `index` questions).
treekeys_cases="tk_root_hit tk_root_hit_pre tk_root_simponly tk_root_simproc
  tk_simp_hit tk_simp_removed tk_simp_other tk_struct_other tk_simp_lit tk_simp_noindex tk_simp_otherkey_hit tk_simp_otherkey_tree
  tk_simp_prio tk_simp_rev tk_simp_unrev tk_simp_deep tk_simp_alias tk_simp_eta tk_simp_proj tk_simp_prefix
  tk_scope_active tk_scope_inactive tk_simp_unfold tk_simp_rfl tk_simproc_code tk_simp_listed tk_simp_exact
  tk_simp_direct tk_simp_local_erase tk_scope_marker tk_simp_shape tk_simp_taken tk_simp_insert_other tk_simp_insert_hit
  tk_simp_other:cache tk_name_erase tk_name_erase_other tk_name_converse tk_name_converse_other tk_name_fold
  tk_grind_hit tk_grind_other tk_grind_struct tk_grind_cases tk_grind_erase tk_grind_listed tk_grind_libprop
  tk_grind_bvdecide tk_grind_bvdecide_meet tk_grind_bvnorm_meet
  tk_grind_bvdecide_norm tk_grind_bvnorm_norm
  tk_inst_hit tk_inst_star tk_inst_prio tk_inst_cache tk_inst_other tk_inst_fvar tk_inst_default
  tk_inst_outparam tk_inst_libsimproc tk_inst_local tk_inst_local_imp tk_inst_local_use tk_inst_local_imp_use
  tk_inst_bykey_other tk_inst_bykey_hit tk_inst_index_whole tk_tree_id_keep
  tk_skip_shared tk_skip_budget tk_skip_held tk_skip_held_inline tk_skip_reduced tk_skip_mismatch tk_skip_star
  tk_skip_nokey tk_skip_unify
  tk_share_hit tk_copy_hit
  tk_simp_bound
  tk_libsimp_grind_keep tk_libsimp_inst_keep tk_libsimp_inner_hit tk_libsimp_inner_other
  tk_seal_whole_ctx tk_seal_whole_get tk_seal_keyed_hit tk_seal_keyed_miss tk_seal_noread_keep tk_seal_name_unfold
  tk_seal_local tk_seal_let tk_seal_at_h tk_seal_simp_all"
treekeys_routes="$(dirname "${BASH_SOURCE[0]}")/../usageKeys.routes"
# one generated case per public route that reads an index (`../usageKeys.routes` rows `whole` and `named`; the cases
# are in treekeys.sh)
while read -r tk_name tk_kind _; do
  [ -z "$tk_name" ] || [ "${tk_name:0:1}" = "#" ] && continue
  [ "$tk_kind" = whole ] || [ "$tk_kind" = named ] || continue
  treekeys_cases+=" tk_route_${tk_name//./_}"
done < "$treekeys_routes"
# one generated case per route of grind and the instance table, run by a library simproc (`tk_sproute_*` in
# treekeys.sh, which uses the same rows), and the generic accessors of their extensions' states
treekeys_cases+=" tk_sproute_grindExt_getState tk_sproute_grindExt_envExtension tk_sproute_grindExt_moduleEntries
  tk_sproute_instanceExtension_envExtension tk_sproute_instanceExtension_moduleEntries"
while read -r tk_name tk_kind _; do
  [ -z "$tk_name" ] || [ "${tk_name:0:1}" = "#" ] && continue
  [ "$tk_kind" = whole ] || [ "$tk_kind" = named ] || continue
  [[ $tk_name = Lean.Meta.Grind.* || $tk_name = Lean.Meta.getGlobalInstancesIndex || $tk_name = Lean.Meta.instanceExtension ||
    $tk_name = Lean.Meta.getErasedInstances ]] || continue
  treekeys_cases+=" tk_sproute_${tk_name//./_}"
done < "$treekeys_routes"
treekeys_cases+=" tk_grind_drop_hit tk_grind_drop_other tk_grind_readd tk_inst_drop_hit tk_inst_drop_other tk_inst_readd
  tk_scope_grow_hit tk_scope_grow_other tk_simp_walk_unfold tk_simp_walk_erased"
# the retrievals of instance synthesis and grind of LINUX-4034's removal controls, and the recorded readers
treekeys_cases+=" tk_inst_none_hit tk_grind_seen tk_rr_keyed tk_rr_bykey tk_rr_erased tk_rr_unfold tk_rr_letunfold
  tk_grind_reinsert tk_grind_param"
# the covering cases of the keyed readers LINUX-4034's widened scan found untested (`tk_cov_*`)
treekeys_cases+=" tk_cov_erase_hit tk_cov_erase_other tk_cov_simpa_hit tk_cov_simpa_other tk_cov_simpa_bang_hit
  tk_cov_simpa_bang_other tk_cov_conv_simp_hit tk_cov_conv_simp_other tk_cov_conv_simptrace_hit tk_cov_conv_dsimp_hit
  tk_cov_conv_dsimp_other tk_cov_conv_dsimptrace_hit tk_cov_simp_all_trace_hit tk_cov_simp_all_trace_other
  tk_cov_simp_set_whole tk_cov_lia_hit tk_cov_lia_other tk_cov_cutsat_hit tk_cov_cutsat_other tk_cov_grind_erase_hit
  tk_cov_grind_erase_other tk_cov_grind_erasecases_hit tk_cov_grind_erasecases_other tk_cov_grind_funcc_hit
  tk_cov_grind_funcc_other tk_cov_grind_ext_hit tk_cov_grind_ext_other tk_cov_bvdecide_trace_hit
  tk_cov_bvdecide_trace_other tk_cov_grind_trace_whole
  tk_cov_grind_field_callback tk_cov_bvcheck_hit tk_cov_bvcheck_other tk_cov_grind_seq_whole"
# the writer's own check takes a returned simp theorem by its name and orientation
treekeys_cases+=" tk_simp_conv tk_simp_conv_fwd"
if [ -z "${CASES:-}" ]; then
  CASES= i=0
  for c in $treekeys_cases; do
    if [ $((i % SLICES)) = $((SLICE - 1)) ]; then CASES+=" $c"; fi
    i=$((i + 1))
  done
fi
export CASES
