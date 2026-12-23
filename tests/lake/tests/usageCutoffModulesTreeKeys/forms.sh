#!/usr/bin/env bash
# The pairs of the simp, grind and instance keys (../usageKeys.list, KIND `pair`), a covered case of each key and the
# pairs below, in module form, each slice `FORM/sN/test.sh` in one form. A's part is played by `T/A.lean` and
# `T/Z.lean`, the fixture B reads and its importer that carries the state-1 change; B's by `T/B.lean`, the reader,
# which imports both (cases in ../usageCutoffCompiled/treekeys.sh). The slice sets the form for `modulize.py`:
#   plain   A and Z `module` files, B a non-`module` file with plain imports (`MODULE_PLAIN=T.B`)
#   import  every file a `module` file, B importing A and Z with `import` (`MODULE_IMPORT`)
#   public  the same with `public import`
#   all     the same with `import all`
export SLICED_CASES="tk_simp_hit tk_simp_prio tk_simp_lit tk_simp_other tk_struct_other tk_root_simponly
  tk_root_simproc tk_tree_id_keep tk_skip_shared tk_simp_insert_other tk_scope_inactive tk_name_erase_other
  tk_name_converse_other tk_name_fold tk_seal_keyed_miss tk_seal_noread_keep tk_seal_local tk_seal_let tk_seal_at_h
  tk_seal_simp_all
  tk_grind_hit tk_grind_attr_hit tk_grind_attr_other tk_grind_other tk_grind_struct tk_grind_bvdecide
  tk_grind_bvdecide_meet tk_grind_bvnorm_meet tk_libsimp_grind_keep tk_libsimp_inner_other
  tk_inst_nocode_hit tk_inst_nocode_other tk_inst_other tk_inst_fvar tk_inst_local tk_inst_local_imp
  tk_inst_local_use tk_inst_local_imp_use tk_libsimp_inst_keep tk_inst_bykey_other tk_code_only"
SLICED_CASES+=" tk_simp_otherkey_tree tk_skip_held tk_skip_held_inline tk_dflt_empty tk_cov_erase_other
  tk_cov_simpa_other tk_cov_simpa_bang_other tk_cov_conv_simp_other tk_cov_conv_dsimp_other
  tk_cov_simp_all_trace_other tk_grind_drop_other tk_grind_param tk_grind_reinsert tk_cov_lia_other
  tk_cov_cutsat_other tk_cov_grind_erase_other tk_cov_grind_erasecases_other tk_cov_grind_funcc_other
  tk_cov_grind_ext_other tk_cov_bvdecide_trace_other tk_cov_bvcheck_other tk_inst_drop_other tk_simp_conv
  tk_simp_conv_fwd"
# ../test.sh runs the seal cases in the `public import` form, the default of `MODULE_FIXTURES=1`.
if [ "${MODULE_IMPORT:-}" = 'public import' ]; then
  SLICED_CASES=$(printf '%s\n' $SLICED_CASES | grep -v '^tk_seal_' | tr '\n' ' ')
fi

# Two module-system reads cover changes that the keys alone would not:
# * B runs code at elaboration (`#eval`), so in every form it loads Z's IR, and a change of Z's compiled code compiles B
#   for its key's IR pin (the cases module-pinned.txt lists), as every instance Z defines with code does;
# * under `import all`, B's record holds Z's exported names and the declarations of A that Z gives a non-local
#   attribute (Lake's rule `exported-names`), so a change of these compiles B in the `all` form (`tk_forms_names`).
# So the pairs below change neither: each changes an attribute of a declaration Z already has. Simp: `tk_simp_prio`
# and `tk_name_fold`, the priority of Z's lemma. Grind: Z's theorem about `gP`, which B's `grind` retrieves, gains
# `grind =`, and B compiles and now proves its goal (`tk_grind_attr_hit`); the same for Z's theorem about `gR`, which it
# never meets, keeps B (`tk_grind_attr_other`). Instances: Z's instance of `MyC Nat`, which B's query unifies with, is
# raised above A's, and B compiles and now proves its goal (`tk_inst_nocode_hit`); the same for Z's instance of
# `MyC String` keeps B (`tk_inst_nocode_other`). Z's instances are `noncomputable`, and B asks for `MyC Nat` in a proof
# only, so that no code uses them. On the base, which reads the grind set and the class whole, B compiles.
tk_grind_attr_z() { # P R: the attributes of Z's theorems about `gP` and `gR`
  tk_z "${1:+$1 }theorem zgP (n : Nat) : gP n = n := by unfold gP; rfl
${2:+$2 }theorem zgR (n : Nat) : gR n = n := by unfold gR; rfl"
}
tk_grind_attr_hit_s0() { rd_package; tk_a; tk_grind_attr_z '' ''; tk_b grind 'gP 3 = 3'; }
tk_grind_attr_hit_s1() { tk_grind_attr_z '@[grind =]' ''; }
tk_grind_attr_hit_c_check() { tk_reason; rd_compiled && rd_message 2 0 && rd_message 1; }
tk_grind_attr_other_s0() { tk_grind_attr_hit_s0; }
tk_grind_attr_other_s1() { tk_grind_attr_z '' '@[grind =]'; }
tk_grind_attr_other_c_check() { tk_reason; tk_keep && rd_message 2; }
tk_inst_nocode_z() { # NAT STRING: the priorities of Z's instances of `MyC Nat` and `MyC String`
  tk_z "noncomputable instance (priority := $1) zn : MyC Nat := ⟨2⟩
noncomputable instance (priority := $2) zs : MyC String := ⟨5⟩"
}
tk_inst_nocode_hit_s0() { rd_package; tk_inst_a; tk_inst_nocode_z low low; tk_b rfl 'MyC.v (α := Nat) = 2'; }
tk_inst_nocode_hit_s1() { tk_inst_nocode_z high low; }
tk_inst_nocode_hit_c_check() { tk_reason; rd_compiled && rd_message 2 0 && rd_message 1; }
tk_inst_nocode_other_s0() { tk_inst_nocode_hit_s0; }
tk_inst_nocode_other_s1() { tk_inst_nocode_z low high; }
tk_inst_nocode_other_c_check() { tk_reason; tk_keep && rd_message 2; }

# The IR pin alone (`tk_code_only`): only Z's compiled code changes. `zc` is public but not `@[expose]`d, so its body
# is not in Z's `.olean`, the exported part, which keeps its bytes, while Z's `.ir` changes; Z gains no declaration and
# no entry. Z is written as a `module` file, which modulize.py leaves as it is (it would expose `zc`). B, whose simp
# key sees no code, compiles for its key's pin of Z's IR (site `modsys`) in each form, and on the base. The check
# compares Z's outputs with those of state 0, so that the case fails if the edit ever reaches Z's `.olean`.
tk_code_only_z() { printf 'module\npublic import T.A\npublic def zc (n : Nat) : Nat := n + %s\n' "$1" > T/Z.lean; }
tk_code_only_s0() { rd_package; tk_a; tk_code_only_z 1; tk_b simp 'myF (myG 3) = 3'; }
tk_code_only_s1() {
  md_save_olean Z
  if [ -f .lake/build/lib/lean/T/Z.ir ]; then cp .lake/build/lib/lean/T/Z.ir "../${PWD##*/}.Z.ir0"; fi
  tk_code_only_z 2
}
tk_code_only_c_check() {
  tk_reason; rd_built && rd_message 1 && [ "$(rd_site rule)" = modsys ] && md_same_olean Z &&
    [ -f "../${PWD##*/}.Z.ir0" ] && ! cmp -s .lake/build/lib/lean/T/Z.ir "../${PWD##*/}.Z.ir0"
}

# The uncovered cases whose change adds a name to Z, or gives or takes a non-local attribute in Z on a declaration of
# A: in the `all` form B compiles for its record of Z's exported names (on the base, for its whole read).
tk_forms_names="tk_simp_lit tk_struct_other tk_root_simponly tk_root_simproc tk_tree_id_keep tk_skip_shared
  tk_simp_insert_other tk_scope_inactive tk_name_converse_other tk_seal_keyed_miss tk_seal_noread_keep tk_seal_local
  tk_seal_let tk_seal_at_h tk_seal_simp_all tk_grind_other tk_grind_struct tk_grind_bvdecide tk_grind_bvdecide_meet
  tk_grind_bvnorm_meet tk_libsimp_grind_keep tk_libsimp_inner_other tk_simp_otherkey_tree tk_skip_held
  tk_skip_held_inline tk_cov_simpa_other tk_cov_simpa_bang_other tk_cov_conv_simp_other tk_cov_conv_dsimp_other
  tk_cov_simp_all_trace_other tk_grind_drop_other tk_grind_param tk_grind_reinsert tk_cov_lia_other
  tk_cov_cutsat_other tk_cov_grind_ext_other tk_cov_bvdecide_trace_other tk_cov_bvcheck_other"
tk_forms_names_check() {
  tk_reason; rd_built || return 1
  [ "${TREEKEYS_BASE:-}" = 1 ] || [ "$(rd_site rule)" = exported-names ]
}
if [ "${MODULE_IMPORT:-}" = 'import all' ]; then
  for tk_c in $tk_forms_names; do eval "${tk_c}_module_c_check() { tk_forms_names_check; }"; done
fi

export MODULE_FIXTURES=1 LAKE_USAGE_CUTOFF_TRACE=1 MODULE_IMPORTERS=T.B
source "$(dirname "${BASH_SOURCE[0]}")/../usageCutoffCompiled/harness.sh"
