#!/usr/bin/env bash
# Imported-data read coverage and precision (LINUX-2693, approved plan 3.2).
# V1 also runs on the whole r19 toolchain: rd_doc rd_range rd_tag rd_find rd_inst.
# Each `sN/test.sh` runs slice N of `reads_cases` (every `SLICES`-th case from the Nth) in its own `work`
# directory, so that ctest runs the slices as separate tests; `CASES` runs a chosen subset instead.
# `../usageCutoffModulesReads/sN/test.sh` runs the same slices with `module` files.
reads_cases="rd_doc rd_doc_first rd_doc_inherit rd_doc_verso rd_range rd_tag
  rd_param rd_dupkey_last rd_dupkey_first rd_dupscope rd_enum rd_state
  rd_write_state rd_modify_state rd_modify_env_state rd_exported_entries
  rd_auto_export rd_deferred_thunk rd_wrapper_state rd_wrapper_modify_state
  rd_scoped rd_open_scoped rd_ns rd_ns_other rd_simp rd_importmodules
  rd_modentries rd_impentries rd_moddoc rd_struct rd_find rd_inst rd_inst_other rd_class_other
  rd_match rd_match_other rd_find_computed rd_find_async rd_contains rd_find_miss rd_fold
  rd_class rd_class_key_other rd_outparam rd_outparam_other rd_isinst rd_isinst_other rd_instprio rd_instprio_other
  rd_instkind rd_instkind_other rd_matchinfo rd_matchinfo_other rd_ns_register rd_ns_register_other
  rd_scoped_key rd_scoped_other
  rd_thm_annotations rd_thm_fold rd_thm_unread
  rd_field_backtrack rd_dotted_backtrack rd_dotted_snapshot rd_dotted_snapshot_new rd_pattern_backtrack
  rd_field_hint rd_dotted_hint rd_pattern_hint
  rd_suggestions rd_stored_suggestions rd_deprecated rd_init_modules
  rd_ref_alias rd_ref_unread rd_header rd_header_decls
  rd_axioms_direct rd_axioms_direct_control rd_axioms_through rd_axioms_through_control
  rd_moddata rd_moddata_entries rd_moddata_other rd_trace rd_doc_other rd_range_other
  rd_tag_other rd_param_other rd_enum_other rd_find_other rd_moddoc_other rd_state_other
  rd_none_doc rd_none_range rd_none_proof rd_none_tag rd_none_use
  rd_doc:cache rd_find:cache rd_none_doc:cache"
# the instance-name readers of S5a's `index` questions, carried from LINUX-4034's c-index: an instance attribute given in
# another module than the declaration's, and both readers in one module (after the cases above, so that each keeps its
# slice)
reads_cases+=" rd_isinst_attr rd_instprio_attr rd_instgrid_member_own rd_instgrid_prio_own rd_instgrid_member_other
  rd_instgrid_prio_other"
if [ -z "${CASES:-}" ]; then
  CASES= i=0
  for c in $reads_cases; do
    if [ $((i % SLICES)) = $((SLICE - 1)) ]; then CASES+=" $c"; fi
    i=$((i + 1))
  done
fi
export CASES
source "$(dirname "${BASH_SOURCE[0]}")/../usageCutoffCompiled/harness.sh"
