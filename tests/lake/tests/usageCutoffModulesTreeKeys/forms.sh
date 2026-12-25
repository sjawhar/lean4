#!/usr/bin/env bash
# The pairs of the simp, grind and instance `index` questions (../usageKeys.list, KIND `pair`), a covered case of each
# and the pairs below, in module form, each slice `FORM/sN/test.sh` in one form. A's part is played by `T/A.lean` and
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
SLICED_CASES+=" tk_simp_otherkey_tree tk_skip_held tk_skip_held_inline tk_cov_erase_other
  tk_cov_simpa_other tk_cov_simpa_bang_other tk_cov_conv_simp_other tk_cov_conv_dsimp_other
  tk_cov_simp_all_trace_other tk_grind_drop_other tk_grind_param tk_grind_reinsert tk_cov_lia_other
  tk_cov_cutsat_other tk_cov_grind_erase_other tk_cov_grind_erasecases_other tk_cov_grind_funcc_other
  tk_cov_grind_ext_other tk_cov_bvdecide_trace_other tk_cov_bvcheck_other tk_inst_drop_other tk_simp_conv
  tk_simp_conv_fwd"
# ../test.sh runs the seal cases in the `public import` form, the default of `MODULE_FIXTURES=1`.
if [ "${MODULE_IMPORT:-}" = 'public import' ]; then
  SLICED_CASES=$(printf '%s\n' $SLICED_CASES | grep -v '^tk_seal_' | tr '\n' ' ')
fi

# The pairs below change an attribute of a declaration Z already has, so that Z gains no declaration and no code.
# Simp: `tk_simp_prio` and `tk_name_fold`, the priority of Z's lemma. Grind: Z's theorem about `gP`, which B's `grind`
# retrieves, gains `grind =`, and B compiles and now proves its goal (`tk_grind_attr_hit`); the same for Z's theorem
# about `gR`, which it never meets, keeps B (`tk_grind_attr_other`). Instances: Z's instance of `MyC Nat`, which B's
# query unifies with, is raised above A's, and B compiles and now proves its goal (`tk_inst_nocode_hit`); the same for
# Z's instance of `MyC String` keeps B (`tk_inst_nocode_other`). Z's instances are `noncomputable`, and B asks for
# `MyC Nat` in a proof only, so that no code uses them. On the base, which reads the grind set and the class whole, B
# compiles.
tk_grind_attr_z() { # P R: the attributes of Z's theorems about `gP` and `gR`
  tk_z "${1:+$1 }theorem zgP (n : Nat) : gP n = n := by unfold gP; rfl
${2:+$2 }theorem zgR (n : Nat) : gR n = n := by unfold gR; rfl"
}
tk_grind_attr_hit_s0() { rd_package; tk_a; tk_grind_attr_z '' ''; tk_b grind 'gP 3 = 3'; }
tk_grind_attr_hit_s1() { tk_grind_attr_z '@[grind =]' ''; }
tk_grind_attr_hit_c_check() {
  tk_reason; rd_compiled && rd_message 2 0 && rd_message 1 && tk_asked 'index Lean.Meta.Grind.grindExt pre symbol gP'
}
tk_grind_attr_other_s0() { tk_grind_attr_hit_s0; }
tk_grind_attr_other_s1() { tk_grind_attr_z '' '@[grind =]'; }
tk_grind_attr_other_c_check() { tk_reason; tk_keep && rd_message 2; }
tk_inst_nocode_z() { # NAT STRING: the priorities of Z's instances of `MyC Nat` and `MyC String`
  tk_z "noncomputable instance (priority := $1) zn : MyC Nat := ⟨2⟩
noncomputable instance (priority := $2) zs : MyC String := ⟨5⟩"
}
tk_inst_nocode_hit_s0() { rd_package; tk_inst_a; tk_inst_nocode_z low low; tk_b rfl 'MyC.v (α := Nat) = 2'; }
tk_inst_nocode_hit_s1() { tk_inst_nocode_z high low; }
tk_inst_nocode_hit_c_check() { tk_reason; rd_compiled && rd_message 2 0 && rd_message 1 && tk_asked 'index '; }
tk_inst_nocode_other_s0() { tk_inst_nocode_hit_s0; }
tk_inst_nocode_other_s1() { tk_inst_nocode_z low high; }
tk_inst_nocode_other_c_check() { tk_reason; tk_keep && rd_message 2; }

# Only Z's compiled code changes (`tk_code_only`). `zc` is public but not `@[expose]`d, so its body is not in Z's
# `.olean`, the exported part, which keeps its bytes, while Z's `.ir` changes; Z gains no declaration and no entry. Z
# is written as a `module` file, which modulize.py leaves as it is (it would expose `zc`). B, whose `simp` neither
# retrieves nor runs `zc`, asks no question that `zc`'s code answers, so it is kept in each form (LINUX-4034 compiled
# it for its key's pin of Z's IR), on the base too, whose `whole` question of the simp set holds since Z's entries do
# not change. The check compares Z's outputs with those of state 0, so that the case fails if the edit ever reaches Z's
# `.olean`.
tk_code_only_z() { printf 'module\npublic import T.A\npublic def zc (n : Nat) : Nat := n + %s\n' "$1" > T/Z.lean; }
tk_code_only_s0() { rd_package; tk_a; tk_code_only_z 1; tk_b simp 'myF (myG 3) = 3'; }
tk_code_only_s1() {
  md_save_olean Z
  if [ -f .lake/build/lib/lean/T/Z.ir ]; then cp .lake/build/lib/lean/T/Z.ir "../${PWD##*/}.Z.ir0"; fi
  tk_code_only_z 2
}
tk_code_only_c_check() {
  tk_reason; rd_kept && rd_message 1 && md_same_olean Z &&
    [ -f "../${PWD##*/}.Z.ir0" ] && ! cmp -s .lake/build/lib/lean/T/Z.ir "../${PWD##*/}.Z.ir0"
}

# Under `import all` B loads Z's private view, and its `index` questions are answered over that view: a change of Z
# that no retrieval of B's returns keeps B in the `all` form as in the others (LINUX-4034's rule `exported-names`,
# which compiled B in that form for each name Z exports, has no question in the question traces).

if [ -z "${CASES:-}" ]; then
  CASES= tk_i=0
  for tk_c in $SLICED_CASES; do
    if [ $((tk_i % SLICES)) = $((SLICE - 1)) ]; then CASES+=" $tk_c"; fi
    tk_i=$((tk_i + 1))
  done
fi
export CASES MODULE_FIXTURES=1 MODULE_IMPORTERS=T.B
source "$(dirname "${BASH_SOURCE[0]}")/../usageCutoffCompiled/harness.sh"
