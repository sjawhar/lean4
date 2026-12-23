#!/usr/bin/env bash
# Index keys (LINUX-4034, Key 2 of LINUX-2693's finer keys), selected by usageCutoffTreeKeys rather than all_cases. A
# module that reads the simp set by key compiles again only when an entry that one of its queries could return on
# the tree it ran on changed (or a name it asked about), and is kept when the entries that changed are ones its
# queries could not return. `B` computes `v` with a tactic and prints it; `Z`, which `B` imports, changes in state 1.
# Every case is also built from scratch with the cutoff off and compared, and the kept outputs must be byte for byte
# those of a clean build (`run_case`).

# `A`: the functions and the simp lemma `B` uses. `Z $1`: `A`'s importer with the state-1 change. `B $1 $2 $3`: `v` is 1
# when the tactic `$1` proves `$2`, else 2, with `$3` before it (`open`). The tactic runs in the alternative's own goal
# (`suffices`), and `done` makes it fail there when goals remain, so `first` sees the failure: a nested `by` would run
# after `first` and log its unsolved goals instead.
tk_a() {
  cat > T/A.lean <<'EOF'
def myF (n : Nat) : Nat := n
def myG (n : Nat) : Nat := n
def myQ (n : Nat) : Nat := n
def myH (n : Nat) : Nat := n
def myK (a _b : Nat) : Nat := a
abbrev myAl (n : Nat) : Nat := myF n
structure P where
  x : Nat
@[simp] theorem myF_myG (n : Nat) : myF (myG n) = n := rfl
theorem myH_eq2 (n : Nat) : myH n = n := rfl
@[irreducible] def gP (n : Nat) : Nat := n
@[irreducible] def gR (n : Nat) : Nat := n
inductive Col where
  | red | blue
EOF
}
tk_z() { printf 'import T.A\ndef z0 : Nat := 0\n%s\n' "$1" > T/Z.lean; }
tk_b() {
  printf 'import T.A\nimport T.Z\n%s\ndef v : Nat := by\n  first | (suffices _h : %s from 1; (%s); done) | exact 2\n#eval v\n' \
    "${3:-}" "$2" "$1" > T/B.lean
}
tk_files() { rd_package; tk_a; tk_z "${3:-}"; tk_b "$1" "$2"; }
# Prints B's usage-cutoff decision of the state-1 build (`usage cutoff: decision T.B: ...`, under
# LAKE_USAGE_CUTOFF_TRACE), so that a run shows why B compiled or was kept; never fails.
tk_reason() { grep -E 'usage cutoff: decision T\.B: ' "$(rd_log 1)" | sed 's/^/REASON /' || echo 'REASON none for T.B'; }
# The site of B's refusal by the selection of a trie (LINUX-4034): rule `read-tree`, the provider MODULE (the first
# module of the closure whose part of the digest changed), the part CAUSE (`tree-selection` or `tree-visited`), and
# QUERY `query` (a query index and its stop point) or `none` (neither: no recorded query selects, or visits, the
# module's current entries). Not checked on a toolchain without the key, nor in a removal control (`TK_CONTROL`,
# `tk_rm_define`), whose switches move the decision to the layer it checks instead (`tk_rm_caught`).
tk_tree_site() {
  [ "${TREEKEYS_BASE:-}" = 1 ] || [ -n "${TK_CONTROL:-}" ] && return 0
  local r m c q s
  r=$(rd_site rule) m=$(rd_site module) c=$(rd_site cause) q=$(rd_site query) s=$(rd_site stop)
  echo "SITE rule=$r module=$m cause=$c query=$q stop=$s"
  [ "$r" = read-tree ] && [ "$m" = "$1" ] && [ "$c" = "$2" ] || return 1
  case $3 in
    query) [ -n "$q" ] && [ -n "$s" ] ;;
    none) [ -z "$q" ] && [ -z "$s" ] ;;
    *) return 1 ;;
  esac
}
# The keep check of a case whose behaviour Key 2 makes new: B kept (and its messages those of a fresh build, which
# `run_case` compares). In base mode (`TREEKEYS_BASE=1`, for a toolchain without the key, such as 020f39a96bf5), B
# compiled instead, as the base reads the set whole.
tk_keep() { if [ "${TREEKEYS_BASE:-}" = 1 ]; then rd_built; else rd_kept; fi; }

# The planted root-entry control (SIFT's decision on the simp key, dispatch://LINUX-2693/comment/4b4a1cd3-230f-4a58-
# 85eb-1cab971b8cdd, item 2): a query that stops at the root of a tree still read that tree's root-level entries.
#
# `tk_root_hit`: no simp lemma has root `myQ` in state 0, so B's simp queries of `myQ 3` stop at the root of the simp
# set's tries. Z's new lemma `myQ n = n` is a root-level entry of the post trie that the query returns: B must compile
# again and now close its goal. `tk_root_hit_pre` is the same with a `↓` lemma, in the pre trie.
tk_root_hit_s0() { tk_files simp 'myQ 3 = 3'; }
tk_root_hit_s1() { tk_z '@[simp] theorem myQ_eq (n : Nat) : myQ n = n := rfl'; }
tk_root_hit_c_check() { tk_reason; rd_compiled && rd_message 2 0 && rd_message 1; }
tk_root_hit_pre_s0() { tk_root_hit_s0; }
tk_root_hit_pre_s1() { tk_z '@[simp ↓] theorem myQ_eq (n : Nat) : myQ n = n := rfl'; }
tk_root_hit_pre_c_check() { tk_reason; rd_compiled && rd_message 2 0 && rd_message 1; }
#
# The same new root-level entry in a tree that another of B's root-stopped queries ran on keeps B:
# `tk_root_simponly`: B's `simp only [myH_eq2]` on `myQ (myG 3)` queries its own `simp only` set, whose only roots are
# `myH` and the builtins' (`eq_self`, `iff_self`), so that query stops at the root `myQ`; B's `simp` (a read of the simp
# set by key) never meets `myQ`. Z's new `myQ` lemma is not in the `simp only` set, so neither tactic can see it.
# `tk_root_simproc`: A has two `myQ` lemmas, so B's simp-set query of `myQ (myG 3)` walks below the root `myQ` and stops
# at `myG`, where no lemma has a child; its simproc query stops at the root, since no simproc has root `myQ`. Z adds a
# third `myQ` lemma, `myQ 2 = 2`, to the simp set: the simp-set query cannot return it (`myG` there, not `2`), and the
# `myQ` node already had more than one child, so the walk is the same. The simproc trie gains nothing.
# Before LINUX-4034 a query was recorded without its tree, and each of these root-stopped queries selected every simp
# entry under `myQ`; on 020f39a96bf5, which reads the simp set whole, B compiles again too.
tk_root_simponly_s0() {
  rd_package; tk_a; tk_z ''
  cat > T/B.lean <<'EOF'
import T.A
import T.Z
def v : Nat := by
  first | (suffices _h : myQ (myG 3) = myG 3 from 1; (simp only [myH_eq2]); done) | exact 2
def w : Nat := by
  first | (suffices _h : myF (myG 3) = 3 from 1; (simp); done) | exact 2
#eval v
#eval w
EOF
}
tk_root_simponly_s1() { tk_root_hit_s1; }
tk_root_simponly_c_check() { tk_reason; tk_keep && rd_message 2 && rd_message 1; }
tk_root_simproc_a() {
  tk_a
  printf '@[simp] theorem myQ_zero : myQ 0 = 0 := rfl\n@[simp] theorem myQ_one : myQ 1 = 1 := rfl\n' >> T/A.lean
}
tk_root_simproc_s0() { rd_package; tk_root_simproc_a; tk_z ''; tk_b simp 'myQ (myG 3) = 3'; }
tk_root_simproc_s1() { tk_z '@[simp] theorem myQ_two : myQ 2 = 2 := rfl'; }
tk_root_simproc_c_check() { tk_reason; tk_keep && rd_message 2; }
# The key's switch (LAKE_USAGE_KEYS_OFF=simp): `tk_root_simponly` with the simp key off is decided by the whole digest
# its record keeps, as the release before the key decided it, so B compiles again with the same messages.
tk_off_simp_s0() { tk_root_simponly_s0; }
tk_off_simp_s1() { tk_root_simponly_s1; }
tk_off_simp_env() { echo LAKE_USAGE_KEYS_OFF=simp; }
tk_off_simp_c_check() {
  tk_reason; rd_built && rd_message 2 && rd_message 1 || return 1
  # the site names the switch as its cause and the key switched off, with the index and its tree, and no provider
  # (decision records), except on a toolchain without the key, which reads the set whole anyway
  [ "${TREEKEYS_BASE:-}" = 1 ] && return 0
  echo "SITE cause=$(rd_site cause) key=$(rd_site key) extension=$(rd_site extension) tree=$(rd_site tree)" \
    "module=$(rd_site module)"
  [ "$(rd_site cause)" = key-off ] && [ "$(rd_site key)" = simp ] &&
    [ "$(rd_site extension)" = Lean.Meta.simpExtension ] && [ -n "$(rd_site tree)" ] && [ -z "$(rd_site module)" ]
}

# A new simp lemma that B's query `myF (myG 3)` returns, of higher priority, rewrites to `myQ 3`: B compiles again and
# no longer closes its goal (`tk_simp_hit`), at Z's part of the selection, which B's query selects. A new structure
# (`mk.injEq`, `mk.sizeOf_spec`, a `SizeOf` instance) or a simp lemma about a constant B never queries: B is kept
# (`tk_struct_other`, `tk_simp_other`); on the port, which records a read of the whole simp set, B compiles again.
tk_simp_hit_s0() { tk_files simp 'myF (myG 3) = 3'; }
tk_simp_hit_s1() { tk_z '@[simp high] theorem myF_myG2 (n : Nat) : myF (myG n) = myQ n := rfl'; }
tk_simp_hit_c_check() {
  tk_reason; rd_compiled && rd_message 1 0 && rd_message 2 && tk_tree_site T.Z tree-selection query
}
# A lemma that B's query `myF (myG 3)` returns, of lower priority than A's, so that simp never tries it (B uses nothing
# of Z), removed from Z: B compiles again with the same result, at Z's part of the selection, which no recorded query
# selects any more, as Z has no entry left (`tk_simp_removed`)
tk_simp_removed_s0() {
  tk_files simp 'myF (myG 3) = 3' '@[simp low] theorem myF_myG3 (n : Nat) : myF (myG n) = n := rfl'
}
tk_simp_removed_s1() { tk_z ''; }
tk_simp_removed_c_check() {
  tk_reason; rd_built && rd_message 1 0 && rd_message 1 && tk_tree_site T.Z tree-selection none
}
tk_simp_other_s0() { tk_files simp 'myF (myG 3) = 3'; }
tk_simp_other_s1() { tk_z $'def zNew (n : Nat) : Nat := n\n@[simp] theorem zNew_eq (n : Nat) : zNew n = n := rfl'; }
tk_simp_other_c_check() { tk_keep && rd_message 1; }
tk_struct_other_s0() { tk_files simp 'myF (myG 3) = 3'; }
tk_struct_other_s1() { tk_z $'structure NewS where\n  a : Nat\n  b : Nat'; }
tk_struct_other_c_check() { tk_keep && rd_message 1; }

# Review findings on 5036f1f2 (UsageCutoff.TreeKeys.TreeKeysReview1), each a B the first version kept stale.
# A reader that looks at a field of the simp set itself reads it whole (`tk_simp_direct`, finding 1).
tk_simp_direct_s0() {
  tk_files simp 'myF (myG 3) = 3'
  sed -i '1i import Lean' T/B.lean
  printf 'theorem myQ_eq2 (n : Nat) : myQ n = n := rfl\n' >> T/A.lean
  cat >> T/B.lean <<'EOF'
open Lean Meta in
#eval show CoreM Unit from do
  logInfo m!"lemma {(← getSimpTheorems).lemmaNames.toList.any (·.key == `myQ_eq2)}"
EOF
}
tk_simp_direct_s1() { tk_z 'attribute [simp] myQ_eq2'; }
tk_simp_direct_c_check() { rd_compiled && rd_message 'lemma false' 0 && rd_message 'lemma true'; }
# A converse orientation that an import adds erases B's own local entry, which B indexes under other keys (`left`
# where the import has `L`): B's rewrite asked whether it is erased (`tk_simp_local_erase`, finding 2).
tk_local_erase_a() {
  tk_a
  printf 'opaque left : Nat → Nat\nopaque right : Nat → Nat\ndef L (n : Nat) : Nat := left n\n' >> T/A.lean
  printf 'def R (n : Nat) : Nat := right n\n@[simp] axiom h (n : Nat) : L n = R n\n' >> T/A.lean
}
tk_simp_local_erase_s0() {
  rd_package; tk_local_erase_a; tk_z ''
  tk_b simp 'left 0 = right 0' \
    $'set_option allowUnsafeReducibility true\nattribute [local reducible] L R\nattribute [local simp] h'
}
tk_simp_local_erase_s1() { tk_z 'attribute [simp ←] h'; }
tk_simp_local_erase_c_check() { rd_compiled && rd_message 1 0 && rd_message 2; }
# A scoped simp lemma in a namespace whose name was one of the first version's recorder markers (finding 3).
tk_scope_marker_s0() { rd_package; tk_a; tk_z $'namespace _treeKeyed\ndef nDummy : Nat := 0\nend _treeKeyed'
  tk_b simp 'myQ 3 = 3' 'open _treeKeyed'; }
tk_scope_marker_s1() {
  tk_z $'namespace _treeKeyed\ndef nDummy : Nat := 0\n@[scoped simp] theorem myQ_eq (n : Nat) : myQ n = n := rfl\nend _treeKeyed'
}
tk_scope_marker_c_check() { rd_compiled && rd_message 2 0 && rd_message 1; }
# The shape of the walk at the scope of spec v4: a visited node's followed children, the query's computed key, the `*`
# child and every child at or past the query's stop point. A lemma B's query `myK (myG 1) 5` cannot return,
# `myK _ 9`, puts a `*` child under `myK`'s node, which the walk follows: B compiles again (`tk_simp_shape`, finding 5),
# at Z's part of the visited nodes, which that query visits.
tk_simp_shape_s0() {
  tk_files simp 'myK (myG 1) 5 = 1'
  printf '@[simp] theorem myK_c : myK (myG 1) 7 = myG 1 := rfl\n' >> T/A.lean
}
tk_simp_shape_s1() { tk_z '@[simp] theorem myK_d (x : Nat) : myK x 9 = x := rfl'; }
tk_simp_shape_c_check() { tk_reason; rd_built && rd_message 2 && tk_tree_site T.Z tree-visited query; }
# A lemma under the key the query took at a node: B's query `myQ (myG 3)` stops at `myQ`'s node, whose only child is
# `A`'s literal `0`; `myQ (myG 7)` gives it a `myG` child, which the walk follows to `7` and stops: B compiles again
# with the same result (`tk_simp_taken`).
tk_simp_taken_s0() {
  tk_files simp 'myQ (myG 3) = myG 3'
  printf '@[simp] theorem myQ_zero : myQ 0 = 0 := rfl\n' >> T/A.lean
}
tk_simp_taken_s1() { tk_z '@[simp] theorem myQ_g7 : myQ (myG 7) = 7 := rfl'; }
tk_simp_taken_c_check() { rd_built && rd_message 2; }

# Ledger entry 11 (a known gap, shared with the port): B's `simp [myH_eq2]` inserts under the root `myH`, which no query
# of B's reaches. Z adding `@[simp] myH_eq` there keeps B (`tk_simp_insert_other`), although the insertion then
# allocates a little differently (`hbins/hbins.sh` measures by how much); its control, a lemma B's query returns,
# compiles B again (`tk_simp_insert_hit`).
tk_simp_insert_other_s0() { tk_files 'simp [myH_eq2]' 'myF (myG 3) = 3'; }
tk_simp_insert_other_s1() { tk_z '@[simp] theorem myH_eq (n : Nat) : myH n = n := rfl'; }
tk_simp_insert_other_c_check() { tk_keep && rd_message 1; }
tk_simp_insert_hit_s0() { tk_files 'simp [myH_eq2]' 'myF (myG 3) = 3'; }
tk_simp_insert_hit_s1() { tk_z '@[simp high] theorem myF_myG2 (n : Nat) : myF (myG n) = myQ n := rfl'; }
tk_simp_insert_hit_c_check() { rd_compiled && rd_message 1 0 && rd_message 2; }

# The simp set's name readers record the name they ask about (spec v24, "The running simp set is sealed"). B's goal
# never meets `myH`, `myK` or `myQ`, so no query or erased check names them, and Z's change refers to no name B looked
# up (a non-local attribute on a name B resolved compiles B anyway, through Z's `indirect` names): only the reader's
# record makes Z's entry for that name compile B again, with the same value.
# `tk_name_erase`: `simp +autoUnfold [-myH]` erases `myH` with `eraseCore`, which looks up `myH`'s equation list; Z
# plants an equation list for `myH` with a metaprogram. `tk_name_converse`: `open NQ` activates A's scoped
# `simp ←` entry for `myK_q` through `addSimpTheorem`, which asks whether the forward orientation is in the set
# (`eraseIfExists`); Z gives `myK_q` the simp attribute. An entry for a name B never asked about keeps B
# (`tk_name_erase_other`, `tk_name_converse_other`).
tk_name_z() { printf 'import Lean\nimport T.A\ndef z0 : Nat := 0\n%s\n' "$1" > T/Z.lean; }
tk_name_erase_s0() {
  rd_package; tk_a; tk_name_z ''; tk_b 'simp (config := { autoUnfold := true }) [-myH]' 'myF (myG 3) = 3'
}
tk_name_erase_s1() { tk_name_z 'run_meta Lean.Meta.simpExtension.add (.toUnfoldThms `myH #[`myH_eq2])'; }
tk_name_erase_c_check() { tk_reason; rd_built && rd_message 1; }
tk_name_erase_other_s0() { tk_name_erase_s0; }
tk_name_erase_other_s1() { tk_name_z 'run_meta Lean.Meta.simpExtension.add (.toUnfoldThms `myQ #[])'; }
tk_name_erase_other_c_check() { tk_reason; tk_keep && rd_message 1; }
tk_name_converse_s0() {
  rd_package; tk_a; tk_z ''
  printf 'theorem myK_q (n : Nat) : myK n 0 = myQ n := rfl\nnamespace NQ\nattribute [scoped simp ←] myK_q\nend NQ\n' \
    >> T/A.lean
  tk_b simp 'myF (myG 3) = 3' 'open NQ'
}
tk_name_converse_s1() { tk_z 'attribute [simp] myK_q'; }
tk_name_converse_c_check() { tk_reason; rd_built && rd_message 1; }
tk_name_converse_other_s0() { tk_name_converse_s0; }
tk_name_converse_other_s1() { tk_z 'attribute [simp] myH_eq2'; }
tk_name_converse_other_c_check() { tk_reason; tk_keep && rd_message 1; }
# The import itself runs `addSimpTheorem` on every imported simp theorem; that fold is no read of B and records no name:
# Z raises the priority of its own simp lemma, which B's queries never meet, and B is kept (`tk_name_fold`). Were the
# fold recorded, B's record would name every imported simp lemma, and B would compile again.
tk_name_fold_s0() { tk_files simp 'myF (myG 3) = 3' '@[simp low] theorem myQ_one : myQ 1 = 1 := rfl'; }
tk_name_fold_s1() { tk_z '@[simp high] theorem myQ_one : myQ 1 = 1 := rfl'; }
tk_name_fold_c_check() { tk_reason; tk_keep && rd_message 1; }

# The same lemma under a constant B queries at the root but not at the first argument: `myF 0` against `myF (myG 3)`.
# The strict query sees `myG` there, not the literal, so it cannot return the lemma, and the walk does not take the
# literal child the lemma adds to `myF`'s node: B is kept, with the outputs of a fresh compile (`tk_simp_lit`; the
# base, which reads the simp set whole, compiles B). With `index := false` simp reads the root's whole bucket, so B
# compiles again (`tk_simp_noindex`).
tk_simp_lit_s0() { tk_files simp 'myF (myG 3) = 3'; }
tk_simp_lit_s1() { tk_z '@[simp] theorem myF_zero : myF 0 = 0 := rfl'; }
tk_simp_lit_c_check() { tk_keep && rd_message 1; }
tk_simp_noindex_s0() { tk_files 'simp (config := { index := false })' 'myF (myG 3) = 3'; }
tk_simp_noindex_s1() { tk_simp_lit_s1; }
tk_simp_noindex_c_check() { rd_built && rd_message 1; }

# A query's key `.other` (here a lambda) is no wildcard: an entry meets it there only with `.other` or `*`. B's `simp`
# queries `myL (fun x => myG x + 1)` as `myL` with `.other` below, so Z's lemma under the same keys is on its path: B
# compiles again and now closes its goal (`tk_simp_otherkey_hit`). The same lemma keeps B when the query with that
# `.other` key ran on another tree, B's `simp only` set, and B's `simp` never meets `myL` (`tk_simp_otherkey_tree`; the
# base, which reads the simp set whole, compiles B).
tk_otherkey_a() { tk_a; printf 'def myL (f : Nat → Nat) : Nat := f 0\n' >> T/A.lean; }
tk_otherkey_lemma='@[simp] theorem myL_lam : myL (fun x => myG x + 1) = 1 := rfl'
tk_simp_otherkey_hit_s0() { rd_package; tk_otherkey_a; tk_z ''; tk_b simp 'myL (fun x => myG x + 1) = 1'; }
tk_simp_otherkey_hit_s1() { tk_z "$tk_otherkey_lemma"; }
tk_simp_otherkey_hit_c_check() { tk_reason; rd_compiled && rd_message 2 0 && rd_message 1; }
tk_simp_otherkey_tree_s0() {
  rd_package; tk_otherkey_a; tk_z ''
  cat > T/B.lean <<'EOF'
import T.A
import T.Z
def v : Nat := by
  first | (suffices _h : myL (fun x => myG x + 1) = 1 from 1; (simp only [myH_eq2]); done) | exact 2
def w : Nat := by
  first | (suffices _h : myF (myG 3) = 3 from 1; (simp); done) | exact 2
#eval v
#eval w
EOF
}
tk_simp_otherkey_tree_s1() { tk_z "$tk_otherkey_lemma"; }
tk_simp_otherkey_tree_c_check() { tk_reason; tk_keep && rd_message 2 && rd_message 1; }

# Priority alone: `Z`'s lemma rewrites to `myQ n` at low priority, below `A`'s, and B closes its goal; state 1 raises
# it above `A`'s (`tk_simp_prio`).
tk_simp_prio_s0() {
  tk_files simp 'myF (myG 3) = 3' '@[simp low] theorem myF_myG2 (n : Nat) : myF (myG n) = myQ n := rfl'
}
tk_simp_prio_s1() { tk_z '@[simp high] theorem myF_myG2 (n : Nat) : myF (myG n) = myQ n := rfl'; }
tk_simp_prio_c_check() { rd_compiled && rd_message 1 0 && rd_message 2; }

# Reverse orientation: `Z` gives `A`'s `fh` the attribute `simp ←`, which erases the forward lemma (`tk_simp_rev`), and
# the reverse (`tk_simp_unrev`). B closes `myF 3 = 3` with `fh` and `myH`'s unfolding.
tk_rev_a() { tk_a; printf '@[simp] theorem fh (n : Nat) : myF n = myH n := rfl\n' >> T/A.lean; }
tk_simp_rev_s0() { rd_package; tk_rev_a; tk_z ''; tk_b 'simp [myH]' 'myF 3 = 3'; }
tk_simp_rev_s1() { tk_z 'attribute [simp ←] fh'; }
tk_simp_rev_c_check() { rd_compiled && rd_message 1 0 && rd_message 2; }
tk_simp_unrev_s0() { rd_package; tk_rev_a; tk_z 'attribute [simp ←] fh'; tk_b 'simp [myH]' 'myF 3 = 3'; }
tk_simp_unrev_s1() { tk_z ''; }
tk_simp_unrev_c_check() { rd_compiled && rd_message 2 0 && rd_message 1; }

# The writer's own check takes a theorem that a retrieval returned for an imported entry by its name and its
# orientation (`Simp.Origin.returnedId`). B's `simp [← fooC]` adds the converse of A's conditional simp lemma `fooC`,
# which has `fooC`'s name: B's query of `myQ 3` returns that converse, whose discharger then fails on `3 = 5`, and no
# query of B's reaches A's forward `fooC` (`myH _`). The converse is no imported entry, so B's record names no miss
# (`uncovered`) and reads the simp set by key, and B is kept across Z's simp lemma under a root B never queries
# (`tk_simp_conv`). Taken by its name alone, the converse made A's `fooC` a miss and the simp set a whole read, which
# compiled B. `tk_simp_conv_fwd`: B's `simp` proves `myH 5 = myQ 5` with A's forward `fooC`, which its query of
# `myH 5` selects: no miss, and B is kept. Their controls (`tk_rm_rule_simp_conv`, `tk_rm_rule_simp_conv_fwd`) take the
# rule out.
tk_conv_a() {
  tk_a; printf '@[simp] theorem fooC (n : Nat) (h : n = 5) : myH n = myQ n := by subst h; rfl\n' >> T/A.lean
}
# B's `.usage` (state 1) names no miss of the writer's own check: an empty `uncovered`, no `self-check-miss` whole read
tk_no_miss() {
  [ "${TREEKEYS_BASE:-}" = 1 ] && return 0
  local u
  u=$(usepack_part .lake/build/lib/lean/T/B.usepack u) || return 1
  echo "MISSES $(printf '%s' "$u" | grep -oE '"uncovered":\[[^]]*\]' | head -c 300)"
  printf '%s' "$u" | grep -q '"uncovered":\[\]' && ! printf '%s' "$u" | grep -q '"self-check-miss"'
}
# MOD: B's `.usage` (state 1) names a miss of the writer's own check in MOD's simp set entries, trie 1
tk_miss_of() {
  local u
  u=$(usepack_part .lake/build/lib/lean/T/B.usepack u) || return 1
  echo "MISSES $(printf '%s' "$u" | grep -oE '"uncovered":\[[^]]*\]' | head -c 300)"
  printf '%s' "$u" | grep -qF "[\"simp\",[\"${1//./\",\"}\"],[\"Lean\",\"Meta\",\"simpExtension\"],1]"
}
tk_simp_conv_s0() { rd_package; tk_conv_a; tk_z ''; tk_b 'simp [← fooC]' 'myQ 3 = 3'; }
tk_simp_conv_s1() { tk_simp_other_s1; }
tk_simp_conv_c_check() { tk_reason; tk_keep && rd_message 2 && tk_no_miss; }
tk_simp_conv_fwd_s0() { rd_package; tk_conv_a; tk_z ''; tk_b simp 'myH 5 = myQ 5'; }
tk_simp_conv_fwd_s1() { tk_simp_other_s1; }
tk_simp_conv_fwd_c_check() { tk_reason; tk_keep && rd_message 1 && tk_no_miss; }

# An empty bucket gains a deep match: no simp lemma has root `myQ` in state 0, so B's query of `myQ (myG (myF 3))`
# reached no position below the root (`tk_simp_deep`).
tk_simp_deep_s0() { tk_files simp 'myQ (myG (myF 3)) = 3'; }
tk_simp_deep_s1() { tk_z '@[simp] theorem myQ_deep (n : Nat) : myQ (myG (myF n)) = n := rfl'; }
tk_simp_deep_c_check() { rd_compiled && rd_message 2 0 && rd_message 1; }

# The query's keys are the retrieval's, after reducible unfolding: B's `myAl 3` is queried as `myF 3`
# (`tk_simp_alias`). Eta: B's `fun x => myF x` is queried as `myF`, and simp also queries the application inside it; a
# new lemma about `myF` reruns B (`tk_simp_eta`). A projection: B's `p.x` is
# queried as the projection of `P` (`tk_simp_proj`).
tk_simp_alias_s0() { tk_files simp 'myAl 3 = 3'; }
tk_simp_alias_s1() { tk_z '@[simp] theorem myF_eq (n : Nat) : myF n = n := rfl'; }
tk_simp_alias_c_check() { rd_compiled && rd_message 2 0 && rd_message 1; }
tk_simp_eta_s0() { tk_files simp '(fun x => myF x) = myG'; }
tk_simp_eta_s1() { tk_z '@[simp] theorem myF_eq : myF = myG := rfl'; }
tk_simp_eta_c_check() { rd_compiled && rd_message 2 0 && rd_message 1; }
tk_simp_proj_s0() { tk_files 'intro p; simp' '∀ p : P, p.x = 7'; }
tk_simp_proj_s1() { tk_z '@[simp] axiom px_seven (p : P) : p.x = 7'; }
tk_simp_proj_c_check() { rd_compiled && rd_message 2 0 && rd_message 1; }

# A lemma for a partial application: B's `myK 1 2` is an over-application of `myK 1`, which `getMatchWithExtra` tries
# only if the root bucket of `myK` with one argument is not empty (`tk_simp_prefix`).
tk_simp_prefix_s0() { tk_files simp 'myK 1 2 = 1'; }
tk_simp_prefix_s1() { tk_z '@[simp] theorem myK_one (a : Nat) : myK a = fun _ => a := rfl'; }
tk_simp_prefix_c_check() { rd_compiled && rd_message 2 0 && rd_message 1; }

# Scoped simp lemmas: `Z` adds one in namespace `N`, which B opens (`tk_scope_active`, a namespace with no scoped simp
# entry in state 0) or does not open (`tk_scope_inactive`).
tk_scope_z() { tk_z $'namespace N\ndef nDummy : Nat := 0\n'"$1"$'\nend N'; }
tk_scope_active_s0() { rd_package; tk_a; tk_scope_z ''; tk_b simp 'myQ 3 = 3' 'open N'; }
tk_scope_active_s1() { tk_scope_z '@[scoped simp] theorem myQ_eq (n : Nat) : myQ n = n := rfl'; }
tk_scope_active_c_check() { rd_compiled && rd_message 2 0 && rd_message 1; }
tk_scope_inactive_s0() { rd_package; tk_a; tk_scope_z ''; tk_b simp 'myF (myG 3) = 3'; }
tk_scope_inactive_s1() { tk_scope_active_s1; }
tk_scope_inactive_c_check() { tk_keep && rd_message 1; }

# A definition marked `@[simp]` unfolds by its equations (`tk_simp_unfold`); a theorem used by `dsimp` stops being
# rfl (`tk_simp_rfl`).
tk_simp_unfold_s0() { tk_files simp 'myQ 3 = 3'; }
tk_simp_unfold_s1() { tk_z 'attribute [simp] myQ'; }
tk_simp_unfold_c_check() { rd_compiled && rd_message 2 0 && rd_message 1; }
tk_simp_rfl_s0() { tk_files dsimp 'myQ 3 = 3' '@[simp] theorem myQ_eq (n : Nat) : myQ n = n := rfl'; }
tk_simp_rfl_s1() { tk_z '@[simp] theorem myQ_eq (n : Nat) : myQ n = n := (Eq.refl n).trans (Eq.refl n)'; }
tk_simp_rfl_c_check() { rd_compiled && rd_message 1 0 && rd_message 2; }

# A simproc that declines in state 0 and rewrites in state 1, with the same keys: B tried it both times
# (`tk_simproc_code`). The port records the simproc set's entries, which do not change, so it keeps a stale B.
tk_simproc_z() {
  printf 'import T.A\nimport Lean\nopen Lean Meta Simp\ndef z0 : Nat := 0\nsimproc myDecl (myQ _) := fun e => do\n  %s\n' \
    "$1" > T/Z.lean
}
tk_simproc_code_s0() { rd_package; tk_a; tk_simproc_z 'return .continue'; tk_b simp 'myQ 3 = 3'; }
tk_simproc_code_s1() {
  tk_simproc_z $'let_expr myQ n ← e | return .continue\n  return .visit { expr := n }'
}
tk_simproc_code_c_check() { rd_compiled && rd_message 2 0 && rd_message 1; }

# A reader that lists the simp set gets it from `getSimpTheorems`, a whole read: B compiles again for an entry no query
# of it returns (`tk_simp_listed`).
tk_simp_listed_s0() {
  tk_files simp 'myF (myG 3) = 3'
  sed -i '1i import Lean' T/B.lean
  cat >> T/B.lean <<'EOF'
open Lean in
#eval show CoreM Unit from do
  let n := (← Meta.getSimpTheorems).post.size
  logInfo m!"listed {decide (n > 0)}"
EOF
}
tk_simp_listed_s1() { tk_simp_other_s1; }
tk_simp_listed_c_check() { rd_built && rd_message 1 && rd_message 'listed true'; }
# `exact?` lists every imported declaration (`LazyDiscrTree` reads `EnvironmentHeader.moduleData`, which records all
# imported declarations and the module headers), a whole read that no key refines (cause not-keyed): B, whose `simp`
# alone would be kept across `tk_simp_other`'s change, compiles again (`tk_simp_exact`). `gP` is irreducible, so
# `exact?` needs a lemma of the library rather than `rfl`.
tk_simp_exact_s0() {
  tk_files simp 'myF (myG 3) = 3'
  printf 'theorem gP_id (n : Nat) : gP n = n := by unfold gP; rfl\n' >> T/A.lean
  printf 'example : gP 4 = 4 := by exact?\n' >> T/B.lean
}
tk_simp_exact_s1() { tk_simp_other_s1; }
tk_simp_exact_c_check() {
  tk_reason; rd_built && rd_message 1 || return 1
  [ "${TREEKEYS_BASE:-}" = 1 ] || [ "$(rd_site cause)" = not-keyed ]
}

# Grind (commit 2). `gP` and `gR` are opaque, so B's `grind` proves `gP 3 = 3` only with an E-matching theorem about
# `gP`. A new theorem whose symbols B's grind found reruns B (`tk_grind_hit`); one about `gR`, which B never meets, keeps
# it (`tk_grind_other`), as does a new structure (`tk_grind_struct`); on the port, which records a read of the whole
# grind set, both compile B again. A cases type B's grind asks about reruns it (`tk_grind_cases`); a grind erasure in Z
# is Z's own, so B is kept, on the port too (`tk_grind_erase`).
tk_grind_a() { tk_a; printf '@[grind =] theorem gP_eq (n : Nat) : gP n = n := by unfold gP; rfl\n' >> T/A.lean; }
tk_grind_hit_s0() { tk_files grind 'gP 3 = 3'; }
tk_grind_hit_s1() { tk_z '@[grind =] theorem gP_eq (n : Nat) : gP n = n := by unfold gP; rfl'; }
tk_grind_hit_c_check() { rd_compiled && rd_message 2 0 && rd_message 1; }
tk_grind_other_s0() { tk_files grind 'gP 3 = 3'; }
tk_grind_other_s1() { tk_z '@[grind =] theorem gR_eq (n : Nat) : gR n = n := by unfold gR; rfl'; }
tk_grind_other_c_check() { tk_keep && rd_message 2; }
# `tk_grind_other` with the grind key off (LAKE_USAGE_KEYS_OFF=grind): the whole digest decides, so B compiles again.
tk_off_grind_s0() { tk_grind_other_s0; }
tk_off_grind_s1() { tk_grind_other_s1; }
tk_off_grind_env() { echo LAKE_USAGE_KEYS_OFF=grind; }
tk_off_grind_c_check() {
  tk_reason; rd_built && rd_message 2 || return 1
  [ "${TREEKEYS_BASE:-}" = 1 ] || [ "$(rd_site cause)" = key-off ]
}
tk_grind_struct_s0() { rd_package; tk_grind_a; tk_z ''; tk_b grind 'gP 3 = 3'; }
tk_grind_struct_s1() { tk_z $'structure NewS where\n  a : Nat\n  b : Nat'; }
tk_grind_struct_c_check() { tk_keep && rd_message 1; }
tk_grind_cases_s0() { tk_files grind '∀ c : Col, c = .red ∨ c = .blue'; }
tk_grind_cases_s1() { tk_z 'attribute [grind cases eager] Col'; }
tk_grind_cases_c_check() { rd_built; }
tk_grind_erase_s0() { rd_package; tk_grind_a; tk_z ''; tk_b grind 'gP 3 = 3'; }
tk_grind_erase_s1() { tk_z 'attribute [-grind] gP_eq'; }
tk_grind_erase_c_check() { rd_kept && rd_message 1; }
# A grind reader that also lists the grind set through the public getter (`getEMatchTheorems`, a whole read, which wins
# over its keyed reads) compiles again on `tk_grind_other`'s change, which its `grind` alone would keep it across; the
# reason names the public getter (`tk_grind_listed`).
tk_grind_listed_s0() {
  tk_grind_other_s0
  sed -i '1i import Lean' T/B.lean
  cat >> T/B.lean <<'EOF'
open Lean in
#eval show CoreM Unit from do
  let n := (← Meta.Grind.grindExt.getEMatchTheorems).getOrigins.length
  logInfo m!"listed {decide (n > 0)}"
EOF
}
tk_grind_listed_s1() { tk_grind_other_s1; }
tk_grind_listed_c_check() {
  tk_reason; rd_built && rd_message 2 && rd_message 'listed true' || return 1
  [ "${TREEKEYS_BASE:-}" = 1 ] || [ "$(rd_site cause)" = public-getter ]
}
# A grind propagator that a library registers (P's `initialize`, which runs when B imports P) runs in B's `grind` on
# `gP 3` and lists the theorems of grind's goal, a read no recorder sees: B's keyed reads in that run cannot stand, so
# each is read whole (cause library-callback). On `tk_grind_other`'s change, which B's `grind` alone would keep it
# across, B compiles again, and the propagator now finds `gR_eq` (`tk_grind_libprop`).
tk_grind_libprop_p() {
  cat > T/P.lean <<'EOF'
import Lean
import T.A
open Lean Meta Grind
initialize
  registerBuiltinUpwardPropagator ``gP fun _ => do
    let found := (← get).ematch.thmMap.any (·.getOrigins.any (·.key == `gR_eq))
    logInfo m!"gR_eq {found}"
EOF
}
tk_grind_libprop_s0() { rd_package; tk_grind_a; tk_z ''; tk_grind_libprop_p; tk_b grind 'gP 3 = 3' 'import T.P'; }
tk_grind_libprop_s1() { tk_grind_other_s1; }
tk_grind_libprop_c_check() {
  tk_reason; rd_compiled && rd_message 'gR_eq false' 0 && rd_message 'gR_eq true' && rd_message 1 || return 1
  [ "${TREEKEYS_BASE:-}" = 1 ] || [ "$(rd_site cause)" = library-callback ]
}
# `bv_decide` (and `bv_decide?`, `bv_check`, `bv_normalize`) runs grind's machinery with the default `grind` attribute's
# parameters, which grind's own code alone reads: it reads them by key, as `grind` without a tactic sequence does, so a
# grind theorem under a constant B's goal never meets keeps B (`tk_grind_bvdecide`). On the heavy runs, 882 of 3,563
# compiled modules read the grind set whole through `bv_decide`'s whole read, 868 of them using `bv_decide`.
tk_grind_bvdecide_s0() {
  rd_package; tk_a; tk_z ''; tk_b bv_decide '∀ x : BitVec 8, x &&& 0 = 0' 'import Std.Tactic.BVDecide'
}
tk_grind_bvdecide_s1() { tk_grind_other_s1; }
tk_grind_bvdecide_c_check() { tk_reason; tk_keep && rd_message 1; }
# These tactics take an `MVarId` target (`.mvarIdTarget`), which their Sym-based preprocessing handles: they build no
# grind goal and retrieve no grind theorem (only grind's own bv integration, a `.grindTarget`, does, inside the `grind`
# tactic). So even a grind theorem under the head of B's goal, `HAnd.hAnd` in `x &&& 0 = 0`, keeps B, after `bv_decide`
# (`tk_grind_bvdecide_meet`) and after `bv_normalize` (`tk_grind_bvnorm_meet`), and B's outputs, its goal's proof among
# them, equal a clean build's; on the base, which reads the grind set whole, B compiles.
tk_grind_bvdecide_meet_s0() { tk_grind_bvdecide_s0; }
tk_grind_bvdecide_meet_s1() { tk_z '@[grind =] theorem bvAndZero (x : BitVec 8) : x &&& 0 = 0 := by simp'; }
tk_grind_bvdecide_meet_c_check() { tk_reason; tk_keep && rd_message 1; }
tk_grind_bvnorm_meet_s0() {
  rd_package; tk_a; tk_z ''; tk_b bv_normalize '∀ x : BitVec 8, x &&& 0 = 0' 'import Std.Tactic.BVDecide'
}
tk_grind_bvnorm_meet_s1() { tk_grind_bvdecide_meet_s1; }
tk_grind_bvnorm_meet_c_check() { tk_reason; tk_keep && rd_message 1; }
# What these tactics do read of grind's state, they record: the parameters hold grind's norm simp set
# (`Grind.getSimpContext`, a whole read of `normExt` by `SimpExtension.getTheorems`), so a `[grind norm]` lemma Z adds
# makes B compile, after `bv_decide` (`tk_grind_bvdecide_norm`) and after `bv_normalize` (`tk_grind_bvnorm_norm`), on the
# key and on the base alike: the switch to `Grind.mkParamsByKey` keeps that read recorded.
tk_grind_bvdecide_norm_s0() { tk_grind_bvdecide_s0; }
tk_grind_bvdecide_norm_s1() { tk_z '@[grind norm] theorem gR_norm (n : Nat) : gR n = n := by unfold gR; rfl'; }
tk_grind_bvdecide_norm_c_check() { tk_reason; rd_built && rd_message 1; }
tk_grind_bvnorm_norm_s0() { tk_grind_bvnorm_meet_s0; }
tk_grind_bvnorm_norm_s1() { tk_grind_bvdecide_norm_s1; }
tk_grind_bvnorm_norm_c_check() { tk_reason; rd_built && rd_message 1; }

# One generated case per public route to a keyed index's state that reads it (`tests/lake/tests/usageKeys.routes`,
# rows `whole` and `named`, LINUX-4034): B reaches the state through the route and nothing else, by the row's CALL (a
# `MetaM` term; the route's name when the row gives none); Z, which imports `Lean` in both states, adds in state 1 the
# row's CHANGE (Lean text, `\n` for a line break; by default a simp lemma, a grind theorem and an instance), entries of
# the index the route reads under constants no query of B's could reach. The route reads the index whole, so B compiles
# again, and its decision record names the cause public-getter; B's outputs equal a fresh compile's (`run_case`). Each
# case is `tk_route_<route, dots as _>`. A row is `NAME KIND [| CALL [| CHANGE]]`.
tk_routes_file="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/usageKeys.routes"
tk_route_default=$'@[simp] theorem myK_d (x : Nat) : myK x 9 = x := rfl\n@[grind =] theorem myK_g (x : Nat) : myK x 8 = x := rfl\nstructure ZR where\n  x : Nat\ninstance : Inhabited ZR := ⟨⟨0⟩⟩'
tk_route_z() { printf 'import Lean\nimport T.A\ndef z0 : Nat := 0\n%s\n' "$1" > T/Z.lean; }
tk_route_files() { # CALL
  rd_package; tk_a; tk_route_z ''
  # B uses the state it reads (its address), so the compiler cannot drop a pure read whose value is discarded
  printf 'import Lean\nimport T.A\nimport T.Z\nopen Lean Lean.Meta in\n#eval show MetaM Unit from do\n  let r ← (%s)\n  IO.println (if (unsafe ptrAddrUnsafe r) == 0 then "route ran at 0" else "route ran")\n' \
    "$1" > T/B.lean
}
while IFS= read -r tk_row; do
  tk_row=${tk_row%%#*}
  read -r tk_name tk_kind _ <<< "${tk_row%%|*}"
  [ -n "${tk_name:-}" ] || continue
  [ "$tk_kind" = whole ] || [ "$tk_kind" = named ] || continue
  tk_call= tk_change=
  if [[ $tk_row = *'|'* ]]; then
    tk_rest=${tk_row#*|}
    tk_call=${tk_rest%%|*}
    [[ $tk_rest = *'|'* ]] && tk_change=${tk_rest#*|}
  fi
  tk_call=$(echo "$tk_call" | sed 's/^ *//; s/ *$//')
  tk_change=$(echo "$tk_change" | sed 's/^ *//; s/ *$//')
  [ -n "$tk_call" ] || tk_call=$tk_name
  [ -n "$tk_change" ] && tk_change=$(printf '%b' "$tk_change") || tk_change=$tk_route_default
  tk_id=${tk_name//./_}
  eval "tk_route_${tk_id}_s0() { tk_route_files $(printf '%q' "$tk_call"); }"
  eval "tk_route_${tk_id}_s1() { tk_route_z $(printf '%q' "$tk_change"); }"
  eval "tk_route_${tk_id}_c_check() {
    rd_built && rd_message 'route ran' || return 1
    [ \"\${TREEKEYS_BASE:-}\" = 1 ] || [ \"\$(rd_site cause)\" = public-getter ]
  }"
done < "$tk_routes_file"

# Instances. B prints `MyC.v` at the type `$1` names, which instance synthesis decides. A new instance its query
# `MyC Nat` unifies with reruns B: a higher-priority one (`tk_inst_hit`), one for every type (`tk_inst_star`), a
# priority change alone (`tk_inst_prio`), and the same with the lookup made twice, the second served from the cache
# (`tk_inst_cache`). An instance of the same class for another type keeps B (`tk_inst_other`; the base reads the whole
# class and compiles B again), and with the instance key off the class decides again (`tk_off_inst`). `MyC (Fin 3)` for
# B's query `MyC (Fin n)`, `n` a variable, neither unifies nor adds a child the walk takes: B is kept (`tk_inst_fvar`).
# A new default instance reruns a B that elaborates a numeral: default instances stay a whole read
# (`tk_inst_default`). An outParam is a fresh
# metavariable in the query, a wildcard: B's `MyO Nat ?β` conflicts with an added `MyO Nat FreshT`, `FreshT` a type its
# queries never named (`tk_inst_outparam`).
tk_inst_a() {
  cat > T/A.lean <<'EOF'
class MyC (α : Type) where
  v : Nat
instance : MyC Nat := ⟨1⟩
instance (n : Nat) : MyC (Fin n) := ⟨4⟩
class MyD (α : Type) where
  d : α
class MyO (α : Type) (β : outParam Type) where
  f : α → β
instance : MyO Nat Nat := ⟨id⟩
EOF
}
tk_inst_files() {
  rd_package; tk_inst_a; tk_z "${2:-}"
  printf 'import T.A\nimport T.Z\n%s\ndef v : Nat := %s\n#eval v\n' "${3:-}" "$1" > T/B.lean
}
tk_inst_hit_s0() { tk_inst_files 'MyC.v (α := Nat)'; }
tk_inst_hit_s1() { tk_z 'instance (priority := high) : MyC Nat := ⟨2⟩'; }
tk_inst_hit_c_check() { rd_compiled && rd_message 1 0 && rd_message 2; }
tk_inst_star_s0() { tk_inst_files 'MyC.v (α := Nat)'; }
tk_inst_star_s1() { tk_z 'instance (priority := high) (α : Type) : MyC α := ⟨3⟩'; }
tk_inst_star_c_check() { rd_compiled && rd_message 1 0 && rd_message 3; }
tk_inst_prio_s0() { tk_inst_files 'MyC.v (α := Nat)' 'instance (priority := low) zi : MyC Nat := ⟨2⟩'; }
tk_inst_prio_s1() { tk_z 'instance (priority := high) zi : MyC Nat := ⟨2⟩'; }
tk_inst_prio_c_check() { rd_compiled && rd_message 1 0 && rd_message 2; }
tk_inst_cache_s0() { tk_inst_files 'MyC.v (α := Nat) + MyC.v (α := Nat)'; }
tk_inst_cache_s1() { tk_inst_hit_s1; }
tk_inst_cache_c_check() { rd_compiled && rd_message 2 0 && rd_message 4; }
tk_inst_other_s0() { tk_inst_files 'MyC.v (α := Nat)'; }
tk_inst_other_s1() { tk_z 'instance : MyC String := ⟨5⟩'; }
tk_inst_other_c_check() { tk_keep && rd_message 1; }
tk_off_inst_s0() { tk_inst_other_s0; }
tk_off_inst_s1() { tk_inst_other_s1; }
tk_off_inst_env() { echo LAKE_USAGE_KEYS_OFF=inst; }
tk_off_inst_c_check() {
  tk_reason; rd_built && rd_message 1 || return 1
  [ "${TREEKEYS_BASE:-}" = 1 ] || [ "$(rd_site cause)" = key-off ]
}
# A simproc of the library ran in B's `simp`: the instance table stays read by key (a simproc reads only what its
# recorded readers record), and where the keyed reads cannot stand (a library's grind callback, a bound) it falls back to
# the classes B looked up, as on the base, not to a whole read. An instance of another class added in Z keeps B,
# on the base and with the key alike (`tk_inst_libsimproc`; a whole read made F0's warm-12 build compile 15 modules the
# base kept).
tk_inst_libsimproc_z() {
  printf 'import T.A\nimport Lean\nopen Lean Meta Simp\ndef z0 : Nat := 0\nsimproc myDecl (myQ _) := fun _ => do\n  return .continue\n%s\n' \
    "$1" > T/Z.lean
}
tk_inst_libsimproc_s0() {
  rd_package; tk_a
  cat >> T/A.lean <<'EOF'
class MyC (α : Type) where
  v : Nat
instance : MyC Nat := ⟨1⟩
class MyD (α : Type) where
  d : α
EOF
  tk_inst_libsimproc_z ''
  tk_b simp 'myQ 3 = 3' 'def w : Nat := MyC.v (α := Nat) + 10'
  printf '#eval w\n' >> T/B.lean
}
tk_inst_libsimproc_s1() { tk_inst_libsimproc_z 'instance : MyD Nat := ⟨1⟩'; }
tk_inst_libsimproc_c_check() { tk_reason; rd_kept && rd_message 2 && rd_message 11; }
tk_inst_fvar_s0() { tk_inst_files 'w 3' '' 'def w (n : Nat) : Nat := MyC.v (α := Fin n)'; }
tk_inst_fvar_s1() { tk_z 'instance (priority := high) : MyC (Fin 3) := ⟨5⟩'; }
# B's query `MyC (Fin n)`, `n` a local variable, cannot unify with `MyC (Fin 3)`, and the walk does not take the literal
# child `3` gives the `Fin` node (the shape counts only the children a query follows, spec v4): B is kept, with the
# outputs of a fresh compile; the base, which reads the class whole, compiles B again.
tk_inst_fvar_c_check() { tk_keep && rd_message 4; }
tk_inst_default_s0() { tk_inst_files 'MyC.v (α := Nat)' '' '#eval 2 + 3'; }
tk_inst_default_s1() { tk_z '@[default_instance] instance zd : MyD Nat := ⟨1⟩'; }
tk_inst_default_c_check() { rd_built && rd_message 5; }
tk_inst_outparam_s0() {
  rd_package; tk_inst_a; tk_z ''
  printf 'import T.A\nimport T.Z\n#eval MyO.f (3 : Nat)\n' > T/B.lean
}
tk_inst_outparam_s1() {
  tk_z $'structure FreshT where\n  x : Nat\nderiving Repr\ninstance (priority := high) : MyO Nat FreshT := ⟨fun n => ⟨n⟩⟩'
}
tk_inst_outparam_c_check() { rd_compiled && rd_message 3 0 && rd_message '\{ x := 3 \}'; }
# A local instance attribute (`attribute [local instance] x`) changes no read of B's: an instance of another class Z
# adds keeps B, whether x is B's own (`tk_inst_local`) or imported from A, which does not change (`tk_inst_local_imp`),
# and whether B's queries use it (`tk_inst_local_use`, `tk_inst_local_imp_use`).
tk_inst_local_s0() {
  tk_inst_files 'MyC.v (α := Nat)' '' $'@[reducible] def myBoolC : MyC Bool := ⟨7⟩\nattribute [local instance] myBoolC'
}
tk_inst_local_s1() { tk_inst_other_s1; }
tk_inst_local_c_check() { tk_reason; tk_keep && rd_message 1; }
tk_inst_local_imp_s0() {
  tk_inst_files 'MyC.v (α := Nat)' '' 'attribute [local instance] aBoolC'
  printf '@[reducible] def aBoolC : MyC Bool := ⟨7⟩\n' >> T/A.lean
}
tk_inst_local_imp_s1() { tk_inst_other_s1; }
tk_inst_local_imp_c_check() { tk_reason; tk_keep && rd_message 1; }
tk_inst_local_imp_use_s0() {
  tk_inst_files 'MyC.v (α := Bool) + MyC.v (α := Nat)' '' 'attribute [local instance] aBoolC'
  printf '@[reducible] def aBoolC : MyC Bool := ⟨7⟩\n' >> T/A.lean
}
tk_inst_local_imp_use_s1() { tk_inst_other_s1; }
tk_inst_local_imp_use_c_check() { tk_reason; tk_keep && rd_message 8; }
tk_inst_local_use_s0() {
  tk_inst_files 'MyC.v (α := Bool) + MyC.v (α := Nat)' '' \
    $'@[reducible] def myBoolC : MyC Bool := ⟨7⟩\nattribute [local instance] myBoolC'
}
tk_inst_local_use_s1() { tk_inst_other_s1; }
tk_inst_local_use_c_check() { tk_reason; tk_keep && rd_message 8; }
# `Meta.getGlobalInstancesByKey`, for code that inspects the instance table without synthesis (machcsl's `FrameFilter`
# asks which `Frame` instances may unify with a query): its unification query stands for the read, so an instance of
# another class keeps B (`tk_inst_bykey_other`) and one its query unifies with compiles B (`tk_inst_bykey_hit`), while
# `getGlobalInstancesIndex` hands the whole table on and stays a whole read (`tk_inst_index_whole`).
tk_inst_bykey_b() {
  printf 'import T.A\nimport T.Z\nimport Lean\nopen Lean Meta\n#eval show MetaM Unit from do\n  let n := (%s).size\n  logInfo m!"found {n}"\n' \
    "$1" > T/B.lean
}
tk_inst_bykey_s0() {
  rd_package; tk_inst_a; tk_z ''
  # a toolchain without the by-key getter (`TREEKEYS_BASE=1`) runs B with the whole read it replaces, which returns the
  # same entries
  if [ "${TREEKEYS_BASE:-}" = 1 ]; then
    tk_inst_bykey_b '← (← getGlobalInstancesIndex).getUnify (mkApp (mkConst ``MyC) (mkConst ``Nat))'
  else tk_inst_bykey_b '← getGlobalInstancesByKey (mkApp (mkConst ``MyC) (mkConst ``Nat))'; fi
}
tk_inst_bykey_other_s0() { tk_inst_bykey_s0; }
tk_inst_bykey_other_s1() { tk_inst_other_s1; }
tk_inst_bykey_other_c_check() { tk_reason; tk_keep && rd_message 'found 1'; }
tk_inst_bykey_hit_s0() { tk_inst_bykey_s0; }
tk_inst_bykey_hit_s1() { tk_inst_hit_s1; }
tk_inst_bykey_hit_c_check() { tk_reason; rd_compiled && rd_message 'found 1' 0 && rd_message 'found 2'; }
tk_inst_index_whole_s0() {
  rd_package; tk_inst_a; tk_z ''
  tk_inst_bykey_b '← (← getGlobalInstancesIndex).getUnify (mkApp (mkConst ``MyC) (mkConst ``Nat))'
}
tk_inst_index_whole_s1() { tk_inst_other_s1; }
tk_inst_index_whole_c_check() {
  tk_reason; rd_built && rd_message 'found 1' || return 1
  [ "${TREEKEYS_BASE:-}" = 1 ] || [ "$(rd_site cause)" = public-getter ]
}

# The tree recorder keeps no reference to a query's expressions (recorders keep none of the compile's objects): it
# knows a node by its identity (its address and its expression data), and a child position takes the key of the first
# node of its identity that the retrieval computes after it: B's query of `myK (myF 1) (myG 2)`, along A's lemma under
# `myK (myF _) (myG _)`, keeps its keys below the root, so a lemma under `myK (myH _) (myH _)` keeps B
# (`tk_tree_id_keep`).
tk_tree_id_keep_s0() {
  tk_files simp 'myK (myF 1) (myG 2) = 1'
  printf '@[simp] theorem myK_fg (a b : Nat) : myK (myF a) (myG b) = a := rfl\n' >> T/A.lean
}
tk_tree_id_keep_s1() { tk_z '@[simp] theorem myK_hh (a b : Nat) : myK (myH a) (myH b) = a := rfl'; }
tk_tree_id_keep_c_check() { tk_reason; tk_keep && rd_message 1; }

# A child the retrieval drops unkeyed (a star edge, a key mismatch, a missing edge) may be freed, and a node the compile
# allocates later at its address would take its position. So the retrieval reports each dropped child first
# (`noteTreeSkip`), while it holds it: the recorder keeps the child's content hash, and only a later key event of the
# same content claims the position; otherwise it stays unknown. One case per way to drop a child, each compiling B for
# a lemma whose keys at the dropped position are the child's own:
#   tk_skip_mismatch  the star edge under `myK`, then the key `myH` against `myG 2`, drops `2`; the `myF` edge keys
#                     `2` later, so the position takes `2` and a lemma under `myK (myF 1) (myG 2)` compiles B;
#   tk_skip_star      the star edge under `myK _ (myG _)` drops `3` in `myH 3`; the `myF` edge keys `3` later, so a
#                     lemma under `myK (myF 1) (myG (myH 3))` compiles B;
#   tk_skip_nokey     under `myK _ (myK2 _ 0)` no edge has `myG`, which drops `3` and `0`; the `myF` edge keys them
#                     later, so a lemma under `myK (myF 1) (myK2 (myG 3) _)` compiles B;
#   tk_skip_unify     instance synthesis's unification query of `MyC3 Nat (Array Nat) Unit`: under the star edge no
#                     edge has `Array`, which drops its `Nat`; the `Nat` edge keys it later, so an instance of
#                     `MyC3 Nat (Array Nat) Unit` compiles B, which then prints that instance's value.
# In each, the dropped child is keyed later on another branch, so a key event of another node between the two would
# take its position, with the wrong key.
# With LEAN_USAGE_TREE_SKIP_OFF_TEST=1 (a test switch: skip events do not skip, and the next key event claims each
# slot they dropped, as a temporary the compile allocates at a freed child's address would without them) each of these
# keeps B wrongly: the switch is their removal control, and each fails under it. `tk_skip_shared`: in the first case's
# query, the position of `2`, dropped on the star branch, is keyed on the `myF` branch with the same content, so a lemma
# under `myK (myF 1) (myG 5)` keeps B.
# Held children (LINUX-4034's architect's conditions): `2` is a field of `myG 2`, a field of the query's root, which the
# retrieval holds until the query ends (it passes the root to `Lean.noteTreeEnd`): such a child owns its address and
# needs no content hash. `tk_skip_held` is `tk_skip_shared` with LEAN_USAGE_TREE_ID_BUDGET_TEST=2 (a test switch: past
# this node budget a dropped child keeps no hash), and still keeps B. `tk_skip_held_inline` is the same through Z's
# library simproc, which builds the query `myK (myF 1) (myG 2)` inline from a value read as it runs, and keeps no
# reference to it after the retrieval: only the retrieval holds the root. LEAN_USAGE_TREE_HELD_OFF_TEST=1 (a test
# switch: no child is held) is their removal control. A child the retrieval reaches through a reduced parent is another
# object's field and keeps the hash: in `tk_skip_reduced` the simproc's query is `myK (myF 1) ?m` with `?m := myG 2`,
# whose `2` the retrieval reaches by instantiating `?m`, and the hash claims its position (B kept); `tk_skip_budget` is
# the same with LEAN_USAGE_TREE_ID_BUDGET_TEST=2, past which that child keeps no hash: its position stays unknown and B
# compiles.
tk_skip_shared_s0() {
  tk_files simp 'myK (myF 1) (myG 2) = 1'
  printf '%s\n' '@[simp] theorem myK_sh (n : Nat) : myK n (myH 3) = n := rfl' \
    '@[simp] theorem myK_fg1 (n : Nat) : myK (myF 1) (myG n) = myF 1 := rfl' >> T/A.lean
}
tk_skip_shared_s1() { tk_z '@[simp] theorem myK_fg5 : myK (myF 1) (myG 5) = myF 1 := rfl'; }
tk_skip_shared_c_check() { tk_reason; tk_keep && rd_message 2; }
tk_skip_budget_env() { echo LAKE_LEAN_ENV=LEAN_USAGE_TREE_ID_BUDGET_TEST LEAN_USAGE_TREE_ID_BUDGET_TEST=2; }
tk_skip_held_s0() { tk_skip_shared_s0; }
tk_skip_held_s1() { tk_skip_shared_s1; }
tk_skip_held_env() { tk_skip_budget_env; }
tk_skip_held_c_check() { tk_reason; tk_keep && rd_message 2; }
# Z's library simproc on B's `myQ 3` (`tk_seal_s0`'s B) runs BODY, a retrieval of the simp set; A has the lemmas of
# `tk_skip_shared`, and state 1 adds its lemma `myK_fg5` to Z.
tk_skip_lib_s0() {
  rd_package; tk_a
  printf '%s\n' '@[simp] theorem myK_sh (n : Nat) : myK n (myH 3) = n := rfl' \
    '@[simp] theorem myK_fg1 (n : Nat) : myK (myF 1) (myG n) = myF 1 := rfl' >> T/A.lean
  tk_libsimp_z "$1" ''; tk_b simp 'myQ 3 = 3'
}
tk_skip_lib_s1() { tk_libsimp_z "$1" '@[simp] theorem myK_fg5 : myK (myF 1) (myG 5) = myF 1 := rfl'; }
tk_skip_inline_body() {
  if [ "${TREEKEYS_BASE:-}" = 1 ]; then tk_seal_whole_ctx_body; return; fi
  printf '%s\n' '  let n := (← IO.monoNanosNow) % 1 + 2'
  tk_seal_use '(← getMatchingSimpTheorems (mkApp2 (mkConst ``myK) (mkApp (mkConst ``myF) (mkNatLit 1))
      (mkApp (mkConst ``myG) (mkNatLit n)))).size == 99'
}
tk_skip_held_inline_s0() { tk_skip_lib_s0 "$(tk_skip_inline_body)"; }
tk_skip_held_inline_s1() { tk_skip_lib_s1 "$(tk_skip_inline_body)"; }
tk_skip_held_inline_env() { tk_skip_budget_env; }
tk_skip_held_inline_c_check() { tk_reason; tk_keep && rd_message 2; }
tk_skip_reduced_body() {
  if [ "${TREEKEYS_BASE:-}" = 1 ]; then tk_seal_whole_ctx_body; return; fi
  printf '%s\n' '  let m ← mkFreshExprMVar (some (mkConst ``Nat))' \
    '  m.mvarId!.assign (mkApp (mkConst ``myG) (mkNatLit 2))'
  tk_seal_use '(← getMatchingSimpTheorems (mkApp2 (mkConst ``myK) (mkApp (mkConst ``myF) (mkNatLit 1))
      m)).size == 99'
}
tk_skip_reduced_s0() { tk_skip_lib_s0 "$(tk_skip_reduced_body)"; }
tk_skip_reduced_s1() { tk_skip_lib_s1 "$(tk_skip_reduced_body)"; }
tk_skip_reduced_c_check() { tk_reason; tk_keep && rd_message 2; }
tk_skip_budget_s0() { tk_skip_reduced_s0; }
tk_skip_budget_s1() { tk_skip_reduced_s1; }
tk_skip_budget_c_check() { tk_reason; rd_built && rd_message 2; }
tk_skip_mismatch_s0() { tk_skip_shared_s0; }
tk_skip_mismatch_s1() { tk_z '@[simp] theorem myK_fg2 : myK (myF 1) (myG 2) = myF 1 := rfl'; }
tk_skip_mismatch_c_check() { tk_reason; rd_built && rd_message 2; }
tk_skip_star_s0() {
  tk_files simp 'myK (myF 1) (myG (myH 3)) = 1'
  printf '%s\n' '@[simp] theorem myK_sg (x y : Nat) : myK x (myG y) = x := rfl' \
    '@[simp] theorem myK_fgh (n : Nat) : myK (myF 1) (myG (myH n)) = myF 1 := rfl' >> T/A.lean
}
tk_skip_star_s1() { tk_z '@[simp] theorem myK_fgh3 : myK (myF 1) (myG (myH 3)) = myF 1 := rfl'; }
tk_skip_star_c_check() { tk_reason; rd_built && rd_message 2; }
tk_skip_nokey_s0() {
  tk_files simp 'myK (myF 1) (myK2 (myG 3) 0) = 1'
  printf '%s\n' 'def myK2 (a _b : Nat) : Nat := a' \
    '@[simp] theorem myK_k2f (x n : Nat) : myK x (myK2 (myF n) 0) = x := rfl' \
    '@[simp] theorem myK_k2h (x n : Nat) : myK x (myK2 (myH n) 0) = x := rfl' \
    '@[simp] theorem myK_fk2g (n m : Nat) : myK (myF 1) (myK2 (myG n) m) = myF 1 := rfl' >> T/A.lean
}
tk_skip_nokey_s1() { tk_z '@[simp] theorem myK_fk2g3 (m : Nat) : myK (myF 1) (myK2 (myG 3) m) = myF 1 := rfl'; }
tk_skip_nokey_c_check() { tk_reason; rd_built && rd_message 2; }
tk_skip_unify_s0() {
  rd_package; tk_a; tk_z ''
  printf '%s\n' 'class MyC3 (α β γ : Type) where' '  v : Nat' 'instance : MyC3 Nat (Array Nat) Bool := ⟨1⟩' \
    'instance {α γ : Type} : MyC3 α Bool γ := ⟨2⟩' 'instance {α β : Type} : MyC3 α β Unit := ⟨4⟩' >> T/A.lean
  printf 'import T.A\nimport T.Z\ndef v : Nat := MyC3.v (α := Nat) (β := Array Nat) (γ := Unit)\n#eval v\n' > T/B.lean
}
tk_skip_unify_s1() { tk_z 'instance : MyC3 Nat (Array Nat) Unit := ⟨3⟩'; }
tk_skip_unify_c_check() { tk_reason; rd_built && rd_message 4 0 && rd_message 3; }

# A subterm the retrieval drops at one position and keys at another (LINUX-4034's architect, on records that differ from
# run to run only in precision). Z's library simproc, which runs in B's `simp` on B's `myQ 3` (`e`), looks up
# `myK (myF e) e'` through the keyed retrieval `Simp.getMatchingSimpTheorems`. At `myK`'s first argument the retrieval
# finds no `myF` edge and drops the `e` under `myF` (a skip event); then it keys the second argument `e'` through the
# star branch's `myQ` edge. When `e'` is `e`, one object, that key event claims the dropped position, which is then
# known with the object's own key `myQ`; when `e'` is a copy (`mkAppN e.getAppFn e.getAppArgs`, built as the simproc
# runs) the dropped position stays unknown. (Copies the code cannot tell apart from `e` are `e`: a goal's two copies
# reach simp's retrieval as one object, since simp's cache returns the first copy's result for the second; the compiler
# shares equal closed terms, and turns `mkApp e.appFn! e.appArg!` back into `e`.) B's record must show which
# (`tk_after_myF`), and in both a lemma under `myK (myF (myQ _)) _` compiles B: a new edge at the node where the query
# stopped changes what it visits there. On a toolchain without the keyed retrieval (`TREEKEYS_BASE=1`) the simproc reads
# the set whole, and B's record holds no query.
tk_share_z() { # SHARED CHANGE: Z's simproc on `myQ _`, with `e` its argument, then CHANGE
  local body
  if [ "${TREEKEYS_BASE:-}" = 1 ]; then body=$(tk_seal_whole_ctx_body)
  else
    if [ "$1" = 1 ]; then body="  let e' := e"; else body="  let e' := mkAppN e.getAppFn e.getAppArgs"; fi
    body+=$'\n'"  let q := mkApp2 (mkConst \`\`myK) (mkApp (mkConst \`\`myF) e) e'"
    body+=$'\n'$(tk_seal_use '(← getMatchingSimpTheorems q).size == 99')
  fi
  printf '%s\n' 'import T.A' 'import Lean' 'open Lean Meta Simp' 'def z0 : Nat := 0' \
    'simproc myDecl (myQ _) := fun e => do' "$body" '  return .continue' "$2" > T/Z.lean
}
tk_share_s0() {
  rd_package; tk_a
  printf '%s\n' '@[simp] theorem myK_hs (n y : Nat) : myK (myH n) y = myH n := rfl' \
    '@[simp] theorem myK_sq (x n : Nat) : myK x (myQ n) = x := rfl' >> T/A.lean
  tk_share_z "$1" ''; tk_b simp 'myQ 3 = 3'
  printf '%s\n' 'import Lean' 'open Lean Meta DiscrTree' 'def c (n : Name) (a : Nat) := (Key.const n a).usageCode' \
    '#eval IO.println s!"CODES {c `myK 2} {c `myF 1} {c `myQ 1}"' > Codes.lean
}
# PACK: what B's queries of `myK (myF _) _` record below `myF` in the pack PACK, one word each: `myQ`, `unknown` or
# another code; `none` when PACK holds no such query. Each recorded query rooted at `myK` goes to stderr as
# `PATH <trie> <keys>`. The cases read B's pack of state 0 (`B0.usepack`, saved before state 1 changes Z): in state 1
# the new lemma's `myF` edge lets the retrieval key the position anyway.
tk_after_myF() {
  local codes
  codes=$("$LAKE" env lean Codes.lean 2>&1 | sed -n 's/^CODES //p')
  usepack_part "$1" u | python3 -c '
import json, sys
k, f, q = (format(int(x), "016x") for x in sys.argv[1].split())
try:
    tq = json.load(sys.stdin)["treeQueries"]
except Exception:
    print("none"); sys.exit()
ks = tq["keys"]; keys = [ks[i:i + 16] for i in range(0, len(ks), 16)]
nm = {k: "myK", f: "myF", q: "myQ", "f" * 16: "unknown"}
def node(seq, i):
    # a recorded query is its nodes in preorder, each node child last argument first; a code`s low byte is its arity
    c = seq[i]
    a = 0 if c in ("f" * 16, "f" * 15 + "e") else int(c, 16) & 0xff
    kids, i = [], i + 1
    for _ in range(a if a < 0xff and c != "f" * 15 + "e" else 0):
        if i >= len(seq):
            break
        kid, i = node(seq, i)
        kids.append(kid)
    return (c, kids), i
after = set()
for t in tq["trees"]:
    if ".".join(t[0]) != "Lean.Meta.simpExtension":
        continue
    for p in t[2]:
        seq = [keys[i] for i in p]
        if not seq or seq[0] != k:
            continue
        print("PATH", t[1], " ".join(nm.get(c, c[-4:]) for c in seq), file=sys.stderr)
        (c, kids), _ = node(seq, 0)
        for kid in kids:
            if kid[0] == f and kid[1]:
                after.add(nm.get(kid[1][0][0], kid[1][0][0]))
print(" ".join(sorted(after)) or "none")' "$codes"
}
tk_share_lemma_q='@[simp] theorem myK_fq (n y : Nat) : myK (myF (myQ n)) y = myF (myQ n) := rfl'
tk_share_hit_s0() { tk_share_s0 1; }
tk_share_save() { cp .lake/build/lib/lean/T/B.usepack B0.usepack 2>/dev/null || true; }
tk_share_hit_s1() { tk_share_save; tk_share_z 1 "$tk_share_lemma_q"; }
tk_share_hit_c_check() {
  local after; tk_reason; after=$(tk_after_myF B0.usepack); echo "AFTER_MYF $after"
  rd_built && rd_message 2 && { [ "${TREEKEYS_BASE:-}" = 1 ] || [ "$after" = myQ ]; }
}
tk_copy_hit_s0() { tk_share_s0 0; }
tk_copy_hit_s1() { tk_share_save; tk_share_z 0 "$tk_share_lemma_q"; }
tk_copy_hit_c_check() {
  local after; tk_reason; after=$(tk_after_myF B0.usepack); echo "AFTER_MYF $after"
  rd_built && rd_message 2 && { [ "${TREEKEYS_BASE:-}" = 1 ] || [ "$after" = unknown ]; }
}

# The recorder keeps at most 100,000 distinct queries (`tree_queries_max`, src/library/usage_digest.cpp); past that its
# record misses queries, so each read by key is read whole (cause recorder-bound). B's `#eval` makes 100,001 distinct
# instance queries, `MyN 0` to `MyN 100000`; on `tk_simp_other`'s change, which B's `simp` alone would keep it across,
# B compiles again (`tk_simp_bound`).
tk_simp_bound_s0() {
  tk_files simp 'myF (myG 3) = 3'
  printf 'class MyN (n : Nat) where\ninstance (n : Nat) : MyN n := ⟨⟩\n' >> T/A.lean
  sed -i '1i import Lean' T/B.lean
  cat >> T/B.lean <<'EOF'
set_option maxHeartbeats 0 in
open Lean Meta in
#eval show MetaM Unit from do
  for i in [0:100001] do
    discard <| synthInstance? (mkApp (mkConst ``MyN) (mkRawNatLit i))
EOF
}
tk_simp_bound_s1() { tk_simp_other_s1; }
tk_simp_bound_c_check() {
  tk_reason; rd_built && rd_message 1 || return 1
  [ "${TREEKEYS_BASE:-}" = 1 ] || [ "$(rd_site cause)" = recorder-bound ]
}

# A library's simproc (Z's `myDecl`, on `myQ _`) that runs in B's keyed `simp` makes B read the simp family whole, the
# simp sets and simprocs whose keyed state that simp call hands it, and nothing else (LINUX-4034's architect, R1):
# code in `SimpM` reaches grind's theorems and the instance table only through a recorded route
# (tests/elab/usageKeysRoutes.lean). Keep halves, B kept: a grind theorem in a bucket B's `grind` never retrieved
# (`tk_libsimp_grind_keep`), and an instance of B's class that its query does not unify with (`tk_libsimp_inst_keep`).
# A simproc that runs `grind` itself leaves grind read by that grind's retrievals: a theorem under the symbol it
# retrieved compiles B (`tk_libsimp_inner_hit`), one in a bucket it did not retrieve keeps B (`tk_libsimp_inner_other`).
tk_libsimp_z() { # BODY CHANGE: Z with the library simproc `myDecl`, whose body runs BODY (lines) first
  printf 'import T.A\nimport Lean\nopen Lean Meta Simp\ndef z0 : Nat := 0\nsimproc myDecl (myQ _) := fun _ => do\n%s\n  return .continue\n%s\n' \
    "$1" "$2" > T/Z.lean
}
tk_libsimp_grind_keep_s0() {
  rd_package; tk_a; tk_libsimp_z '' ''
  tk_b simp 'myQ 3 = 3' $'def g : Nat := by\n  first | (suffices _h : gP 3 = 3 from 1; (grind); done) | exact 2\n#eval g'
}
tk_libsimp_grind_keep_s1() { tk_libsimp_z '' '@[grind =] theorem gR_eq (n : Nat) : gR n = n := by unfold gR; rfl'; }
tk_libsimp_grind_keep_c_check() { tk_reason; tk_keep && rd_message 2; }
tk_libsimp_inst_keep_s0() { tk_inst_libsimproc_s0; }
tk_libsimp_inst_keep_s1() { tk_inst_libsimproc_z 'instance : MyC String := ⟨5⟩'; }
tk_libsimp_inst_keep_c_check() { tk_reason; tk_keep && rd_message 2 && rd_message 11; }
tk_libsimp_inner_body=$'  let goal ← mkFreshExprMVar (← mkEq (mkApp (mkConst ``gP) (mkNatLit 3)) (mkNatLit 3))\n  let t : Elab.TermElabM Unit := do\n    let stx ← `(tactic| grind)\n    discard <| Elab.Tactic.run goal.mvarId! (Elab.Tactic.evalTactic stx)\n  try t.run\' catch _ => pure ()'
tk_libsimp_inner_s0() { rd_package; tk_a; tk_libsimp_z "$tk_libsimp_inner_body" ''; tk_b simp 'myQ 3 = 3'; }
tk_libsimp_inner_hit_s0() { tk_libsimp_inner_s0; }
tk_libsimp_inner_hit_s1() {
  tk_libsimp_z "$tk_libsimp_inner_body" '@[grind =] theorem gP_eq (n : Nat) : gP n = n := by unfold gP; rfl'
}
tk_libsimp_inner_hit_c_check() { tk_reason; rd_built && rd_message 2; }
tk_libsimp_inner_other_s0() { tk_libsimp_inner_s0; }
tk_libsimp_inner_other_s1() {
  tk_libsimp_z "$tk_libsimp_inner_body" '@[grind =] theorem gR_eq (n : Nat) : gR n = n := by unfold gR; rfl'
}
tk_libsimp_inner_other_c_check() { tk_reason; tk_keep && rd_message 2; }

# The running simp set is sealed (LINUX-4034's seal, `Simp.Context`'s private `SealedData` field): a library's simproc
# that runs in B's `simp` reaches it only through its recorded readers. `tk_seal_whole_ctx` (`Simp.Context.simpTheorems`)
# and `tk_seal_whole_get` (`Simp.getSimpTheorems`) read it whole, so Z's new lemma under `myH`, which no retrieval of B
# reaches, compiles B through the whole read (rule read-states, cause public-getter). `tk_seal_keyed_hit`: the simproc
# looks up `myH 7` through the keyed retrieval `Simp.getMatchingSimpTheorems`, which alone meets `myH`, so the same lemma
# compiles B; `tk_seal_keyed_miss`: a lemma under `myK`, which that retrieval does not reach either, keeps B.
# `tk_seal_noread_keep`: a simproc that reads nothing of the set keeps B on the `myH` lemma. `tk_seal_name_unfold`: the
# simproc asks whether `myG` is to unfold (`Simp.Context.isDeclToUnfold`) and, once it is, closes B's goal; Z adds
# `attribute [simp] myG`, an entry of `toUnfold` alone, which no retrieval reaches: B compiles through the name it asked
# about, and now prints 1. (The reverse, Z dropping the entry, compiles B through the simproc it ran instead: a simproc
# that rewrote is a declaration of Z that B used, so any change to Z compiles B.) On a toolchain without
# the seal (`TREEKEYS_BASE=1`), which lacks the keyed retrieval, its cases read the set whole instead.
tk_seal_use() { printf '  if %s then return .done { expr := mkNatLit 0 }' "$1"; }
tk_seal_myH='@[simp] theorem myH_eq (n : Nat) : myH n = n := rfl'
tk_seal_s0() { rd_package; tk_a; tk_libsimp_z "$1" "${2:-}"; tk_b simp 'myQ 3 = 3'; }
tk_seal_whole_ctx_body() { tk_seal_use '(← getContext).simpTheorems.size == 99'; }
tk_seal_whole_ctx_s0() { tk_seal_s0 "$(tk_seal_whole_ctx_body)"; }
tk_seal_whole_ctx_s1() { tk_libsimp_z "$(tk_seal_whole_ctx_body)" "$tk_seal_myH"; }
tk_seal_whole_ctx_c_check() {
  tk_reason; rd_built && rd_message 2 || return 1
  [ "${TREEKEYS_BASE:-}" = 1 ] || [ "$(rd_site cause)" = public-getter ]
}
tk_seal_whole_get_body() { tk_seal_use '(← Simp.getSimpTheorems).size == 99'; }
tk_seal_whole_get_s0() { tk_seal_s0 "$(tk_seal_whole_get_body)"; }
tk_seal_whole_get_s1() { tk_libsimp_z "$(tk_seal_whole_get_body)" "$tk_seal_myH"; }
tk_seal_whole_get_c_check() { tk_seal_whole_ctx_c_check; }
tk_seal_keyed_body() {
  if [ "${TREEKEYS_BASE:-}" = 1 ]; then tk_seal_whole_ctx_body
  else tk_seal_use '(← getMatchingSimpTheorems (mkApp (mkConst ``myH) (mkNatLit 7))).size == 99'; fi
}
tk_seal_keyed_hit_s0() { tk_seal_s0 "$(tk_seal_keyed_body)"; }
tk_seal_keyed_hit_s1() { tk_libsimp_z "$(tk_seal_keyed_body)" "$tk_seal_myH"; }
tk_seal_keyed_hit_c_check() { tk_reason; rd_built && rd_message 2; }
tk_seal_keyed_miss_s0() { tk_seal_s0 "$(tk_seal_keyed_body)"; }
tk_seal_keyed_miss_s1() { tk_libsimp_z "$(tk_seal_keyed_body)" '@[simp] theorem myK_eq (a b : Nat) : myK a b = a := rfl'; }
tk_seal_keyed_miss_c_check() { tk_reason; tk_keep && rd_message 2; }
tk_seal_noread_keep_s0() { tk_seal_s0 ''; }
tk_seal_noread_keep_s1() { tk_libsimp_z '' "$tk_seal_myH"; }
tk_seal_noread_keep_c_check() { tk_reason; tk_keep && rd_message 2; }
tk_seal_name_body() { printf '  if (← getContext).isDeclToUnfold ``myG then return .done { expr := mkNatLit 3 }'; }
tk_seal_name_unfold_s0() { tk_seal_s0 "$(tk_seal_name_body)"; }
tk_seal_name_unfold_s1() { tk_libsimp_z "$(tk_seal_name_body)" 'attribute [simp] myG'; }
tk_seal_name_unfold_c_check() {
  tk_reason; echo "SITE rule=$(rd_site rule) useKind=$(rd_site useKind) declaration=$(rd_site declaration)"
  rd_built && rd_message 2 0 && rd_message 1 && [ "$(rd_site rule)" != extra-changed ]
}

# The simp tactics' own steps read the sealed running set through its recorded readers and write it through its
# writers, never through the public whole read, so they keep B on a lemma Z adds under `myH`, which none of B's
# retrievals reaches: a hypothesis added to the set (`tk_seal_local`, `simp [h]`; its `fvar` entry, `Context.addTheorem`),
# a local definition to unfold (`tk_seal_let`, `simp [x]`; `reduceFVar` asks `Context.isLetDeclToUnfold`), a hypothesis
# simplified (`tk_seal_at_h`, `simp at h`; `simpGoal` erases it from the set, `Context.eraseTheorem`) and `simp_all`
# (`tk_seal_simp_all`; each hypothesis added and erased in turn). A step left on the public whole read would compile B.
tk_seal_local_s0() { tk_files 'intro h; simp [h]' 'myQ 3 = 3 → myQ 3 = 3'; }
tk_seal_local_s1() { tk_z "$tk_seal_myH"; }
tk_seal_local_c_check() { tk_reason; tk_keep && rd_message 1; }
tk_seal_let_s0() { tk_files 'intro x; simp [x]' 'let x := myQ 3; x = myQ 3'; }
tk_seal_let_s1() { tk_z "$tk_seal_myH"; }
tk_seal_let_c_check() { tk_reason; tk_keep && rd_message 1; }
tk_seal_at_h_s0() { tk_files 'intro h; simp at h; trivial' 'myQ 3 = myQ 3 → True'; }
tk_seal_at_h_s1() { tk_z "$tk_seal_myH"; }
tk_seal_at_h_c_check() { tk_reason; tk_keep && rd_message 1; }
tk_seal_simp_all_s0() { tk_files 'intro h; simp_all' 'myQ 3 = myQ 3 → True'; }
tk_seal_simp_all_s1() { tk_z "$tk_seal_myH"; }
tk_seal_simp_all_c_check() { tk_reason; tk_keep && rd_message 1; }

# One generated case per route to grind's theorems or the instance table in the census (`../usageKeys.routes` rows
# `whole` and `named` of grind and the instance table, and the generic accessors of `tk_sproute_generic`), run by the
# library simproc in B's `simp`: the route records its read, so a change of the index it reads compiles B again, with
# B's outputs those of a fresh compile. Each case is `tk_sproute_<id>`.
tk_sproute_grind=$'@[grind =] theorem myK_g (x : Nat) : myK x 8 = x := rfl'
# an instance of a class Z adds, so that no instance query of B's own can reach it
tk_sproute_inst=$'class ZC (α : Type) where\n  z : Nat\ninstance : ZC Nat := ⟨0⟩'
tk_sproute_body() { # CALL
  printf '  let r ← (%s)\n  if (unsafe ptrAddrUnsafe r) == 0 then IO.println "route ran at 0"' "$1"
}
tk_sproute_define() { # ID CALL CHANGE
  eval "tk_sproute_$1_s0() { rd_package; tk_a; tk_libsimp_z $(printf '%q' "$(tk_sproute_body "$2")") ''; tk_b simp 'myQ 3 = 3'; }"
  eval "tk_sproute_$1_s1() { tk_libsimp_z $(printf '%q' "$(tk_sproute_body "$2")") $(printf '%q' "$3"); }"
  eval "tk_sproute_$1_c_check() { tk_reason; rd_built && rd_message 2; }"
}
# ID|CALL|family (grind or inst): the generic accessors of an extension's state, which no routes row names
tk_sproute_generic=(
  'grindExt_getState|return Grind.grindExt.getState (← getEnv)|grind'
  'grindExt_envExtension|return Grind.grindExt.ext.toEnvExtension.getState (← getEnv)|grind'
  'grindExt_moduleEntries|return Grind.grindExt.ext.getModuleEntries (← getEnv) ((← getEnv).getModuleIdx? `T.Z).get!|grind'
  'instanceExtension_envExtension|return instanceExtension.ext.toEnvExtension.getState (← getEnv)|inst'
  'instanceExtension_moduleEntries|return instanceExtension.ext.getModuleEntries (← getEnv) ((← getEnv).getModuleIdx? `T.Z).get!|inst')
for tk_g in "${tk_sproute_generic[@]}"; do
  IFS='|' read -r tk_id tk_call tk_fam <<< "$tk_g"
  if [ "$tk_fam" = grind ]; then tk_sproute_define "$tk_id" "$tk_call" "$tk_sproute_grind"
  else tk_sproute_define "$tk_id" "$tk_call" "$tk_sproute_inst"; fi
done
# the rows of grind and the instance table: a name under `Lean.Meta.Grind.`, or an instance-table route
tk_sproute_row() { [[ $1 = Lean.Meta.Grind.* || $1 = Lean.Meta.getGlobalInstancesIndex || $1 = Lean.Meta.instanceExtension ||
  $1 = Lean.Meta.getErasedInstances ]]; }
while IFS= read -r tk_row; do
  tk_row=${tk_row%%#*}
  read -r tk_name tk_kind _ <<< "${tk_row%%|*}"
  [ -n "${tk_name:-}" ] || continue
  { [ "$tk_kind" = whole ] || [ "$tk_kind" = named ]; } && tk_sproute_row "$tk_name" || continue
  tk_call= tk_change=
  if [[ $tk_row = *'|'* ]]; then
    tk_rest=${tk_row#*|}
    tk_call=${tk_rest%%|*}
    [[ $tk_rest = *'|'* ]] && tk_change=${tk_rest#*|}
  fi
  tk_call=$(echo "$tk_call" | sed 's/^ *//; s/ *$//')
  tk_change=$(echo "$tk_change" | sed 's/^ *//; s/ *$//')
  [ -n "$tk_call" ] || tk_call=$tk_name
  if [ -n "$tk_change" ]; then tk_change=$(printf '%b' "$tk_change")
  elif [[ $tk_name = Lean.Meta.Grind.* ]]; then tk_change=$tk_sproute_grind
  else tk_change=$tk_sproute_inst; fi
  tk_sproute_define "${tk_name//./_}" "$tk_call" "$tk_change"
done < "$tk_routes_file"

# c-index (1) and (7) of LINUX-4034: the removal controls, run by ../usageCutoffRemovalControls (whose cases.sh lists
# them). A control is a case below run with test switches (its `_env`), and names what its run must show
# (`tk_ctl_expect`): `pass`, the case passes and its check names the layer that caught the change, or `stale`, the
# switches keep B, whose outputs then differ from a fresh compile's, so the harness fails the case for that difference,
# which is the control's pass.
declare -gA tk_ctl_expect=()

# (1) Three layers decide a read by key: the selection rule (`treeSelectedByQueries`), the shape digest of the nodes
# the queries visit (`treeVisitedNodes`, part of the selection digest) and the writer's own check (`treeSelfCheck`: an
# entry a retrieval returned that the rule does not select reads the extension whole). The test switches
# LEAN_USAGE_TREE_RULE_OFF_TEST=1, LEAN_USAGE_TREE_SHAPE_OFF_TEST=1 and LEAN_USAGE_TREE_SELF_CHECK_OFF_TEST=1
# (`Lean.ModuleUsage.treeLayerOffTest`) each take one out, in the writer and in Lake's decision alike. In a covered case
# all three out keep B stale, one out leaves the change to the other two, and each layer alone (the other two out)
# catches what it can see: the rule and the shape an entry added along a path a query followed, the writer's check a
# rule that misses an entry a retrieval returned while B compiled, never an entry added later. The covered cases:
#   tk_root_hit       (simp) a lemma under the root `myQ`, where B's query stopped with nothing returned: the shape
#                     alone catches it, the check alone cannot;
#   tk_simp_hit       (simp) a lemma on the path of A's lemma, which B's query returned: the check alone catches the
#                     removed rule's miss of A's lemma, the shape alone cannot (the path's nodes stay the same);
#   tk_inst_hit       (inst) the same with an instance: the check's miss falls back to the classes B looked up;
#   tk_inst_none_hit  (inst) an instance where B's query found none: as tk_root_hit;
#   tk_grind_hit      (grind) a theorem under a symbol B's grind found, where it found none: grind's selection has no
#                     shape digest, so with the rule out nothing sees the new theorem;
#   tk_grind_seen     (grind) a theorem under a symbol B's grind reached through A's theorem, which it returned: with the
#                     rule out, the writer's check must see A's theorem as a miss.
# Each theorem of a grind set that B's grind activates is noted as returned (in memory, never in the record), so with
# the rule in, these make no false miss of the writer's check, and B is kept across a grind theorem Z adds under a symbol
# B never finds:
#   tk_grind_reinsert  A's `gPR`, under `gP (gR _)`, is filed under `gP`; B's grind finds `gP` first, files `gPR` again
#                      under `gR` (its trace shows `reinsert`) and activates it once `gR` is found: checked against its
#                      own bucket in the grind set, `gP`, it is selected (with the rule out, the check's miss);
#   tk_grind_param     A's grind theorem `gR_eq`, given to B's `grind` as a parameter, is activated outside the grind
#                      set's index and not noted: noted, its bucket `gR`, which B's grind never finds, would be a miss.
# A control is `tk_rm_<OFF>_<case without tk_>`, OFF the layers out: `rule`, `shape`, `check`, two of them joined by
# `_`, or `all`. What the run must show: `stale`, or the decision that catches the change, `tree` (the selection
# digest, rule `read-tree`), `self` (the writer's check: rule `read-states`, cause `self-check-miss`) or `classes` (the
# writer's check on the instance table: rule `read-instances`), each after the case's own check, or after `B compiled`
# alone for a case that keeps B (`built:` before it).
tk_inst_none_hit_s0() { tk_inst_files 'by first | exact MyC.v (α := Bool) | exact 2'; }
tk_inst_none_hit_s1() { tk_z 'instance : MyC Bool := ⟨3⟩'; }
tk_inst_none_hit_c_check() { tk_reason; rd_compiled && rd_message 2 0 && rd_message 3; }
tk_grind_seen_s0() {
  tk_files grind 'gP 3 = 3'
  printf '@[grind =] theorem gP_gR (n : Nat) : gP n = gR n := by unfold gP gR; rfl\n' >> T/A.lean
}
tk_grind_seen_s1() { tk_z '@[grind =] theorem gR_eq (n : Nat) : gR n = n := by unfold gR; rfl'; }
tk_grind_seen_c_check() { tk_reason; rd_compiled && rd_message 2 0 && rd_message 1; }
tk_grind_reinsert_s0() {
  rd_package; tk_a; tk_z ''
  printf '@[grind =] theorem gPR (n : Nat) : gP (gR n) = n := by unfold gP gR; rfl\n' >> T/A.lean
  tk_b grind '∀ x : Nat, gP x ≠ 3 → x = gR 3 → False' 'set_option trace.grind.debug.theorem.activate true'
}
tk_grind_reinsert_s1() { tk_z "$tk_sproute_grind"; }
tk_grind_reinsert_c_check() {
  tk_reason; tk_keep && rd_message 1 && grep -q 'reinsert `gPR`' "$(rd_log 0)"
}
tk_grind_param_s0() {
  rd_package; tk_a; tk_z ''
  printf '@[grind =] theorem gR_eq (n : Nat) : gR n = n := by unfold gR; rfl\n' >> T/A.lean
  tk_b 'grind [gR_eq]' 'gP 3 = 3'
}
tk_grind_param_s1() { tk_z "$tk_sproute_grind"; }
tk_grind_param_c_check() { tk_reason; tk_keep && rd_message 2; }
tk_rm_caught() { # tree, self or classes: the decision of B's state-1 build (`rd_site`) is that layer's
  local rule cause
  rule=$(rd_site rule) cause=$(rd_site cause)
  echo "CAUGHT rule=$rule cause=$cause"
  case $1 in
    tree) [ "$rule" = read-tree ] ;;
    self) [ "$rule" = read-states ] && [ "$cause" = self-check-miss ] ;;
    classes) [ "$rule" = read-instances ] ;;
    *) false ;;
  esac
}
tk_rm_define() { # CASE OFF EXPECT
  local c="tk_rm_$2_${1#tk_}" env= l
  for l in ${2//_/ }; do
    case $l in
      rule) env+=" LEAN_USAGE_TREE_RULE_OFF_TEST=1" ;;
      shape) env+=" LEAN_USAGE_TREE_SHAPE_OFF_TEST=1" ;;
      check) env+=" LEAN_USAGE_TREE_SELF_CHECK_OFF_TEST=1" ;;
      all) env+=" LEAN_USAGE_TREE_RULE_OFF_TEST=1 LEAN_USAGE_TREE_SHAPE_OFF_TEST=1 LEAN_USAGE_TREE_SELF_CHECK_OFF_TEST=1" ;;
    esac
  done
  eval "${c}_s0() { $1_s0; }"
  eval "${c}_s1() { $1_s1; }"
  eval "${c}_env() { echo$env; }"
  if [ "$3" = stale ]; then
    eval "${c}_c_check() { TK_CONTROL=1 $1_c_check; }"
    tk_ctl_expect[$c]=stale
  elif [[ $3 = built:* ]]; then
    eval "${c}_c_check() { tk_reason; rd_built && tk_rm_caught ${3#built:}; }"
    tk_ctl_expect[$c]=pass
  else
    eval "${c}_c_check() { TK_CONTROL=1 $1_c_check && tk_rm_caught $3; }"
    tk_ctl_expect[$c]=pass
  fi
}
tk_rm_matrix() { # CASE OFF=EXPECT...
  local c=$1 w
  shift
  for w in "$@"; do tk_rm_define "$c" "${w%%=*}" "${w#*=}"; done
}
tk_rm_matrix tk_root_hit rule=tree shape=tree check=tree shape_check=tree rule_check=tree rule_shape=stale all=stale
tk_rm_matrix tk_simp_hit rule=self shape=tree check=tree shape_check=tree rule_check=stale rule_shape=self all=stale
tk_rm_matrix tk_inst_hit rule=classes shape=tree check=tree shape_check=tree rule_check=stale rule_shape=classes \
  all=stale
tk_rm_matrix tk_inst_none_hit rule=tree shape=tree check=tree shape_check=tree rule_check=tree rule_shape=stale \
  all=stale
tk_rm_matrix tk_grind_hit rule=stale shape=tree check=tree all=stale
tk_rm_matrix tk_grind_seen rule=self all=stale
tk_rm_matrix tk_grind_reinsert rule=built:self
# The writer's check with the rule out (LEAN_USAGE_TREE_RULE_OFF_TEST=1): no query selects any entry, so every imported
# entry a retrieval returned is a miss. `tk_rm_rule_simp_conv_fwd`: B's retrieval returned A's forward `fooC`, and the
# check must name it (an `uncovered` row for T.A, the simp set read whole, B compiled). `tk_rm_rule_simp_conv`: B's
# retrieval returned only the converse that B made, which is no imported entry: the check names no miss, and B is kept
# across Z's unrelated lemma.
tk_rm_rule_simp_conv_fwd_s0() { tk_simp_conv_fwd_s0; }
tk_rm_rule_simp_conv_fwd_s1() { tk_simp_conv_fwd_s1; }
tk_rm_rule_simp_conv_fwd_env() { echo LEAN_USAGE_TREE_RULE_OFF_TEST=1; }
tk_rm_rule_simp_conv_fwd_c_check() { tk_reason; rd_built && tk_rm_caught self && tk_miss_of T.A; }
tk_ctl_expect[tk_rm_rule_simp_conv_fwd]=pass
tk_rm_rule_simp_conv_s0() { tk_simp_conv_s0; }
tk_rm_rule_simp_conv_s1() { tk_simp_conv_s1; }
tk_rm_rule_simp_conv_env() { echo LEAN_USAGE_TREE_RULE_OFF_TEST=1; }
tk_rm_rule_simp_conv_c_check() { tk_simp_conv_c_check; }
tk_ctl_expect[tk_rm_rule_simp_conv]=pass

# (7) The readers that record what B reads of a keyed index: the keyed retrievals for code outside the toolchain
# (`Simp.getMatchingSimpTheorems`, `getGlobalInstancesByKey`) and the running simp set's name readers
# (`Simp.Context.isErased`, `isDeclToUnfold`, `isLetDeclToUnfold`). In each case Z removes in state 1 the entry the read
# found in state 0, which no other read of B's reaches, and B's value changes with it: with the read recorded B compiles
# (`tk_rr_*`), and with the test switch LEAN_USAGE_READ_RECORD_OFF_TEST naming the reader (`Lean.readRecordOffTest`) B
# is kept, stale (`tk_rr_*_off`, a control). The simp readers run in the library simproc `mySP` of `S`, a module that
# no state changes: a simproc that rewrote is a declaration B used, so in Z, which changes, it would compile B anyway.
tk_rr_s() { # BODY: S, with `mySP` on `myQ _`, whose body runs BODY (lines) first
  printf 'import Lean\nimport T.A\nopen Lean Meta Simp\nsimproc mySP (myQ _) := fun _ => do\n%s\n  return .continue\n' \
    "$1" > T/S.lean
}
# COND [A-LINES]: B's value is 1 where `mySP` rewrites `myQ 3` to `3`, which it does when COND holds, else 2; A-LINES
# are added to A. Z is the case's.
tk_rr_files() {
  rd_package; tk_a
  [ -z "${2:-}" ] || printf '%s\n' "$2" >> T/A.lean
  tk_rr_s "$(printf '  if %s then return .done { expr := mkNatLit 3 }' "$1")"
  tk_b simp 'myQ 3 = 3' 'import T.S'
}
# KEYED WHOLE: the reader's COND; on a toolchain without LINUX-4034's seal (`TREEKEYS_BASE=1`), whose running simp set
# is a public field, the simproc asks the set itself instead (WHOLE), a whole read
tk_rr_cond() { if [ "${TREEKEYS_BASE:-}" = 1 ]; then echo "$2"; else echo "$1"; fi; }
tk_rr_check() { # BEFORE AFTER: B's messages in state 0 and state 1
  tk_reason; rd_compiled && rd_message "$1" 0 && rd_message "$2" || return 1
  [ "${TREEKEYS_BASE:-}" = 1 ] || [ "$(rd_site rule)" = read-tree ]
}
tk_rr_keyed_s0() {
  tk_rr_files "$(tk_rr_cond '(← getMatchingSimpTheorems (mkApp (mkConst ``myH) (mkNatLit 7))).size > 0' \
    '(← getContext).simpTheorems.any (·.lemmaNames.contains (.decl `myH_eq))')"
  tk_z "$tk_seal_myH"
}
tk_rr_keyed_s1() { tk_z ''; }
tk_rr_keyed_c_check() { tk_rr_check 1 2; }
# on a toolchain without `getGlobalInstancesByKey` (`TREEKEYS_BASE=1`), B reads the instance table whole instead
tk_rr_bykey_s0() {
  rd_package; tk_inst_a; tk_z 'instance zi : MyC Nat := ⟨2⟩'
  tk_inst_bykey_b "$(tk_rr_cond '← getGlobalInstancesByKey (mkApp (mkConst ``MyC) (mkConst ``Nat))' \
    '← (← getGlobalInstancesIndex).getUnify (mkApp (mkConst ``MyC) (mkConst ``Nat))')"
}
tk_rr_bykey_s1() { tk_z ''; }
tk_rr_bykey_c_check() { tk_rr_check 'found 2' 'found 1'; }
# `simp ←` in Z erases A's forward `hK` as B's import folds the set
tk_rr_erased_s0() {
  tk_rr_files "$(tk_rr_cond '(← getContext).isErased (.decl ``hK)' '(← getContext).simpTheorems.isErased (.decl ``hK)')" \
    '@[simp] theorem hK (n : Nat) : myK n 0 = myH n := rfl'
  tk_z 'attribute [simp ←] hK'
}
tk_rr_erased_s1() { tk_z ''; }
tk_rr_erased_c_check() { tk_rr_check 1 2; }
# `myG` only in `toUnfold`
tk_rr_unfold_s0() {
  tk_rr_files "$(tk_rr_cond '(← getContext).isDeclToUnfold ``myG' '(← getContext).simpTheorems.isDeclToUnfold ``myG')"
  tk_z 'attribute [simp] myG'
}
tk_rr_unfold_s1() { tk_z ''; }
tk_rr_unfold_c_check() { tk_rr_check 1 2; }
# a `toUnfold` entry named as the local definition the simproc asks about
tk_rr_letunfold_s0() {
  tk_rr_files "$(tk_rr_cond '(← getContext).isLetDeclToUnfold ⟨`zz⟩' \
    '(← getContext).simpTheorems.isLetDeclToUnfold ⟨`zz⟩')"
  tk_name_z 'run_meta Lean.Meta.simpExtension.add (.toUnfold `zz)'
}
tk_rr_letunfold_s1() { tk_name_z ''; }
tk_rr_letunfold_c_check() { tk_rr_check 1 2; }
tk_rr_off() { # CASE READER: the control `CASE_off`, CASE with READER's record removed
  eval "$1_off_s0() { $1_s0; }"
  eval "$1_off_s1() { $1_s1; }"
  eval "$1_off_env() { echo LEAN_USAGE_READ_RECORD_OFF_TEST=$2; }"
  eval "$1_off_c_check() { $1_c_check; }"
  tk_ctl_expect[$1_off]=stale
}
tk_rr_off tk_rr_keyed getMatchingSimpTheorems
tk_rr_off tk_rr_bykey getGlobalInstancesByKey
tk_rr_off tk_rr_erased isErased
tk_rr_off tk_rr_unfold isDeclToUnfold
tk_rr_off tk_rr_letunfold isLetDeclToUnfold

# The keyed readers that the audit of LINUX-4034's widened c-index scan found correct but untested, each run by a case:
# a covered/uncovered pair (`_hit`: Z changes an entry the reader reads, and B compiles; `_other`: Z changes one it
# cannot read, and B is kept), or a whole read (`_whole`: the reader reads the index whole, so B compiles on a change no
# query of it meets). `tk_cov_define NAME KIND TACTIC GOAL Z0 Z1 [A-LINES] [PRE]`: B runs TACTIC on GOAL (`tk_b`, PRE
# after its imports), A gets A-LINES, and Z holds Z0 in state 0 and Z1 in state 1.
tk_cov_define() {
  local c=tk_cov_$1 check zw=tk_z
  # a decision on the reader's record: its selection (`read-tree`) or, for a whole read, the state (`read-states`)
  case $2 in
    hit) check='rd_built && tk_cov_site read-tree read-states' ;;
    whole) check='rd_built && tk_cov_site read-states' ;;
    other) check='tk_keep' ;;
  esac
  # a Z that changes an entry by a metaprogram imports Lean in both states
  [[ "$5$6" != *run_meta* ]] || zw=tk_name_z
  eval "${c}_s0() { rd_package; tk_a
    [ -z $(printf '%q' "${7:-}") ] || printf '%s\n' $(printf '%q' "${7:-}") >> T/A.lean
    $zw $(printf '%q' "$5"); tk_b $(printf '%q' "$3") $(printf '%q' "$4") $(printf '%q' "${8:-}"); }"
  eval "${c}_s1() { $zw $(printf '%q' "$6"); }"
  eval "${c}_c_check() { tk_reason; $check; }"
}
# RULE...: the decision rule of B's state-1 build is one of them (on a toolchain without the key, any)
tk_cov_site() {
  [ "${TREEKEYS_BASE:-}" = 1 ] && return 0
  local r
  r=$(rd_site rule)
  [[ " $* " = *" $r "* ]] || { echo "SITE rule=$r, not one of: $*"; return 1; }
}
tk_cov_myQ='@[simp] theorem myQ_eq (n : Nat) : myQ n = n := rfl'
tk_cov_myK='@[simp] theorem myK_d (x : Nat) : myK x 9 = x := rfl'
tk_cov_grindK='@[grind =] theorem myK_g (x : Nat) : myK x 8 = x := rfl'
# `simp [-x]` without autoUnfold: `Simp.Context.erase` asks `SimpTheorems.isLemma`, `isDeclToUnfold` and the equation
# list of `myH` (B warns that `myH` has no `[simp]` attribute until Z gives it one). Z changes the entry by a
# metaprogram: an attribute on `myH`, a name B resolved, would compile B through that name instead.
tk_cov_define erase_hit hit 'simp [-myH]' 'myF (myG 3) = 3' '' 'run_meta Lean.Meta.simpExtension.add (.toUnfold `myH)'
tk_cov_define erase_other other 'simp [-myH]' 'myF (myG 3) = 3' '' \
  'run_meta Lean.Meta.simpExtension.add (.toUnfold `myK)'
# `simpa` and `simpa using!` (`Simpa.evalSimpaCore`), the conv simp tactics and `simp_all?` read the simp set by key
tk_cov_define simpa_hit hit simpa 'myQ 3 = 3' '' "$tk_cov_myQ"
tk_cov_define simpa_other other simpa 'myQ 3 = 3' '' "$tk_cov_myK"
tk_cov_define simpa_bang_hit hit 'simpa using! (rfl : (3 : Nat) = 3)' 'myQ 3 = 3' '' "$tk_cov_myQ"
tk_cov_define simpa_bang_other other 'simpa using! (rfl : (3 : Nat) = 3)' 'myQ 3 = 3' '' "$tk_cov_myK"
tk_cov_define conv_simp_hit hit 'conv => lhs; simp' 'myQ 3 = 3' '' "$tk_cov_myQ"
tk_cov_define conv_simp_other other 'conv => lhs; simp' 'myQ 3 = 3' '' "$tk_cov_myK"
tk_cov_define conv_simptrace_hit hit 'conv => lhs; simp?' 'myQ 3 = 3' '' "$tk_cov_myQ"
tk_cov_define conv_dsimp_hit hit 'conv => lhs; dsimp' 'myQ 3 = 3' '' "$tk_cov_myQ"
tk_cov_define conv_dsimp_other other 'conv => lhs; dsimp' 'myQ 3 = 3' '' "$tk_cov_myK"
tk_cov_define conv_dsimptrace_hit hit 'conv => lhs; dsimp?' 'myQ 3 = 3' '' "$tk_cov_myQ"
tk_cov_define simp_all_trace_hit hit 'simp_all?' 'myQ 3 = 3' '' "$tk_cov_myQ"
tk_cov_define simp_all_trace_other other 'simp_all?' 'myQ 3 = 3' '' "$tk_cov_myK"
# a simp set named in the call (`simp [seval]`): `Context.pushSimpTheorems` takes it from `SimpExtension.getTheorems`,
# a whole read
tk_cov_define simp_set_whole whole 'simp [seval]' 'myF (myG 3) = 3' '' \
  '@[seval] theorem myK_s (x : Nat) : myK x 7 = x := rfl'
# `lia` and `cutsat` read grind's and lia's sets by key (`Grind.getLiaExtensionsByKey`); a theorem is selected once the
# symbol it is filed under is found, so each change is an equation filed under `gP`, which B's goal meets, or `gR`
tk_cov_lia_gP='@[lia =] theorem gP_eq3 (n : Nat) : gP n = n := by unfold gP; rfl'
tk_cov_lia_gR='@[lia =] theorem gR_eq3 (n : Nat) : gR n = n := by unfold gR; rfl'
tk_cov_define lia_hit hit lia 'gP 3 ≤ 3' '' "$tk_cov_lia_gP"
tk_cov_define lia_other other lia 'gP 3 ≤ 3' '' "$tk_cov_lia_gR"
tk_cov_define cutsat_hit hit cutsat 'gP 3 ≤ 3' '' "$tk_cov_lia_gP"
tk_cov_define cutsat_other other cutsat 'gP 3 ≤ 3' '' "$tk_cov_lia_gR"
# grind's name readers: `grind [-x]` asks `Theorems.contains` (`Params.containsEMatch`, `isInjectiveTheorem`), and for
# a type `CasesTypes.contains`. The hit removes Z's attribute on A's `x`; the keep half adds a `funCC` entry for `gR`,
# which B's grind never applies, by a metaprogram: a new attribute or declaration in Z compiles B through the names it
# resolved, which the name-lookup key decides, not this one.
tk_cov_define grind_erase_hit hit 'grind [-gP_eq]' 'gP 3 = 3' 'attribute [grind =] gP_eq' '' \
  'theorem gP_eq (n : Nat) : gP n = n := by unfold gP; rfl'
tk_cov_define grind_erase_other other 'grind [-gP_eq]' 'gP 3 = 3' 'attribute [grind =] gP_eq' \
  $'attribute [grind =] gP_eq\nrun_meta Lean.Meta.Grind.grindExt.add (.funCC `gR)' \
  'theorem gP_eq (n : Nat) : gP n = n := by unfold gP; rfl'
tk_cov_define grind_erasecases_hit hit 'grind [-Col]' '∀ c : Col, c = .red ∨ c = .blue' 'attribute [grind cases] Col' ''
tk_cov_define grind_erasecases_other other 'grind [-Col]' '∀ c : Col, c = .red ∨ c = .blue' \
  'attribute [grind cases] Col' $'attribute [grind cases] Col\nrun_meta Lean.Meta.Grind.grindExt.add (.funCC `gR)'
# `hasFunCCModifier`, asked of each function grind applies (Z's entry by a metaprogram: an attribute on `myK`, a name B
# resolved, would compile B through that name), and `isExtTheorem`, asked of each extensionality theorem of a type whose
# equality grind meets
tk_cov_define grind_funcc_hit hit grind 'myK 1 2 = 1' '' 'run_meta Lean.Meta.Grind.grindExt.add (.funCC `myK)'
tk_cov_define grind_funcc_other other grind 'myK 1 2 = 1' '' 'run_meta Lean.Meta.Grind.grindExt.add (.funCC `gR)'
tk_cov_ext=$'@[ext] structure PE where\n  a : Nat\n  b : Nat\n@[ext] structure PF where\n  a : Nat'
tk_cov_define grind_ext_hit hit grind '∀ p q : PE, p.a = q.a → p.b = q.b → p = q' '' 'attribute [grind ext] PE.ext' \
  "$tk_cov_ext"
tk_cov_define grind_ext_other other grind '∀ p q : PE, p.a = q.a → p.b = q.b → p = q' '' \
  'attribute [grind ext] PF.ext' "$tk_cov_ext"
# `bv_decide?` and `bv_check` (`BVDecide.evalBvTraceTactic`, `evalBvCheckTactic`) read grind's parameters by key and
# their norm simp set whole; the goal closes in their normalization, so `bv_check` reads no proof file
tk_cov_bvnorm='@[grind norm] theorem gR_norm (n : Nat) : gR n = n := by unfold gR; rfl'
tk_cov_bvother='@[grind =] theorem gR_eq (n : Nat) : gR n = n := by unfold gR; rfl'
tk_cov_define bvdecide_trace_hit hit 'bv_decide?' '∀ x : BitVec 8, x &&& 0 = 0' '' "$tk_cov_bvnorm" '' \
  'import Std.Tactic.BVDecide'
tk_cov_define bvdecide_trace_other other 'bv_decide?' '∀ x : BitVec 8, x &&& 0 = 0' '' "$tk_cov_bvother" '' \
  'import Std.Tactic.BVDecide'
tk_cov_define bvcheck_hit hit 'bv_check "B.lrat"' '∀ x : BitVec 8, x &&& 0 = 0' '' "$tk_cov_bvnorm" '' \
  'import Std.Tactic.BVDecide'
tk_cov_define bvcheck_other other 'bv_check "B.lrat"' '∀ x : BitVec 8, x &&& 0 = 0' '' "$tk_cov_bvother" '' \
  'import Std.Tactic.BVDecide'
# `grind?` and a grind tactic sequence (`grind => ...`, whose `Elab.Tactic.Grind.Context.params` hand the state on) read
# the grind set whole (`Elab.Tactic.mkGrindParams`, `mkGrindParamsCore` with `byKey := false`)
tk_cov_define grind_trace_whole whole 'grind?' '(1 : Nat) + 1 = 2' '' "$tk_cov_grindK"
tk_cov_define grind_seq_whole whole 'grind => finish' '(1 : Nat) + 1 = 2' '' "$tk_cov_grindK"
# grind's `field` routes (`Grind.getExtensions`, `Grind.Context.extensions`) hand on grind's running state; code outside
# the toolchain reaches them only as a callback grind runs, here a propagator that `P`, which B imports, registers as
# it initializes: that registration makes every key of B's compile whole (cause library-callback), so a grind theorem Z
# adds under a symbol B never meets compiles B
tk_cov_grind_field_callback_s0() {
  rd_package; tk_a; tk_z ''
  cat > T/P.lean <<'EOF'
import Lean
import T.A
open Lean Meta Grind
def myProp : Propagator := fun _ => do
  let n := (← getExtensions).size + (← readThe Grind.Context).extensions.size
  if n == 0 then throwError "no grind state"
initialize registerBuiltinUpwardPropagator ``gP myProp
EOF
  tk_b grind 'gP 3 = 3' 'import T.P'
}
tk_cov_grind_field_callback_s1() { tk_z "$tk_cov_grindK"; }
tk_cov_grind_field_callback_c_check() {
  tk_reason; rd_built || return 1
  [ "${TREEKEYS_BASE:-}" = 1 ] || [ "$(rd_site cause)" = library-callback ]
}

# c-index (6), SIFT: each key's keep case with that key in the release's default set, which a test extends through
# LAKE_USAGE_KEYS_DEFAULT_OFF_TEST (`Facts.defaultOff`), not through LAKE_USAGE_KEYS_OFF: `decide` reads the key whole,
# so B compiles again, the site's cause is `default-off` and the reason names the default set (`tk_dflt_simp` from
# `tk_simp_other`, `tk_dflt_grind` from `tk_grind_other`, `tk_dflt_inst` from `tk_inst_other`, whose classes decide).
# The setting set but empty names no key, so B is kept as in `tk_simp_other` (`tk_dflt_empty`).
tk_dflt_check() { # MESSAGE...: B compiled with these messages, for the release's default set
  tk_reason; rd_built || return 1
  local m
  for m in "$@"; do rd_message "$m" || return 1; done
  [ "${TREEKEYS_BASE:-}" = 1 ] && return 0
  [ "$(rd_site cause)" = default-off ] &&
    grep -qE "usage cutoff: decision T\.B: compile: .*, and its key [a-z]+ is in the release's default set$" "$(rd_log 1)"
}
tk_dflt_simp_s0() { tk_simp_other_s0; }
tk_dflt_simp_s1() { tk_simp_other_s1; }
tk_dflt_simp_env() { echo LAKE_USAGE_KEYS_DEFAULT_OFF_TEST=simp; }
tk_dflt_simp_c_check() { tk_dflt_check 1; }
tk_dflt_grind_s0() { tk_grind_other_s0; }
tk_dflt_grind_s1() { tk_grind_other_s1; }
tk_dflt_grind_env() { echo LAKE_USAGE_KEYS_DEFAULT_OFF_TEST=grind; }
tk_dflt_grind_c_check() { tk_dflt_check 2; }
tk_dflt_inst_s0() { tk_inst_other_s0; }
tk_dflt_inst_s1() { tk_inst_other_s1; }
tk_dflt_inst_env() { echo LAKE_USAGE_KEYS_DEFAULT_OFF_TEST=inst; }
tk_dflt_inst_c_check() { tk_dflt_check 1; }
tk_dflt_empty_s0() { tk_simp_other_s0; }
tk_dflt_empty_s1() { tk_simp_other_s1; }
tk_dflt_empty_env() { echo LAKE_USAGE_KEYS_DEFAULT_OFF_TEST=; }
tk_dflt_empty_c_check() { tk_reason; tk_keep && rd_message 1; }
# A keep stored with the setting unset, then the same build in the same workspace with the setting naming B's key: the
# key set read whole is part of B's trace, so the stored keep is not served: B is decided again and compiles
# (`tk_dflt_stored`; its second build's log is `NAME.2.log`). Served, B would be replayed with no decision.
tk_dflt_stored_s0() { tk_simp_other_s0; }
tk_dflt_stored_s1() { tk_simp_other_s1; }
tk_dflt_stored_c_check() {
  tk_reason; tk_keep && rd_message 1 || return 1
  [ "${TREEKEYS_BASE:-}" = 1 ] && return 0
  local log=../${PWD##*/}.2.log
  LAKE_USAGE_KEYS_DEFAULT_OFF_TEST=simp "$LAKE" build -v > "$log" 2>&1 || return 1
  grep -E 'usage cutoff: decision T\.B: |(Built|Replayed) T\.B( |$)' "$log" | sed 's/^/SECOND /'
  grep -qE 'Built T\.B( |$)' "$log" && grep -qE '^info: \./T/B[.]lean:[0-9]+:[0-9]+: 1$' "$log" &&
    grep -qE 'usage cutoff: decision T\.B: compile: ' "$log"
}
# The setting only adds to the release's default set: a change that only a key of that set would refine still compiles
# B, read whole, with the reason naming the default set, with the setting unset (`tk_dflt_body`), set but empty
# (`tk_dflt_body_empty`) and naming another key (`tk_dflt_body_simp`). `A.a`'s body alone changes and B uses `a` in a
# definition the kernel checks without unfolding it: a `used-body` read, which the `bodies` key would refine.
tk_dflt_body_s0() { rd_package; printf 'def a := 3\n' > T/A.lean; printf 'import T.A\ndef b := a + 1\n' > T/B.lean; }
tk_dflt_body_s1() { printf 'def a := 4\n' > T/A.lean; }
tk_dflt_body_c_check() {
  tk_reason; rd_built || return 1
  [ "${TREEKEYS_BASE:-}" = 1 ] && return 0
  [ "$(rd_site cause)" = used-body ] &&
    grep -qE "usage cutoff: decision T\.B: compile: a constant it used, a, changed meaning, and its key bodies is in the release's default set$" "$(rd_log 1)"
}
tk_dflt_body_empty_s0() { tk_dflt_body_s0; }
tk_dflt_body_empty_s1() { tk_dflt_body_s1; }
tk_dflt_body_empty_env() { echo LAKE_USAGE_KEYS_DEFAULT_OFF_TEST=; }
tk_dflt_body_empty_c_check() { tk_dflt_body_c_check; }
tk_dflt_body_simp_s0() { tk_dflt_body_s0; }
tk_dflt_body_simp_s1() { tk_dflt_body_s1; }
tk_dflt_body_simp_env() { echo LAKE_USAGE_KEYS_DEFAULT_OFF_TEST=simp; }
tk_dflt_body_simp_c_check() { tk_dflt_body_c_check; }

# Erasure and re-add for grind and the instance table (simp's are `tk_simp_rev`, `tk_simp_unrev` and
# `tk_simp_local_erase`). `attribute [-grind]` and `attribute [-instance]` are local erasures, which Z does not export
# (`tk_grind_erase`), so an entry is erased for B when its import no longer brings it: Z gives a theorem or instance the
# attribute in state 0 and not in state 1. An entry B's read retrieved compiles B by that read (rule read-tree): A's
# `gP_eq`, without which B no longer proves `gP 3 = 3` (`tk_grind_drop_hit`), and Z's `zLow`, below the instance B's
# synthesis takes (`tk_inst_drop_hit`). One under a key B never meets, about `gR` or for `MyC String`, keeps B
# (`tk_grind_drop_other`, `tk_inst_drop_other`; the base, which reads the set whole, compiles B). The re-add: Z erases
# its own entry and in state 1 gives it the attribute again, under the key B's read retrieved, so B compiles by that
# read: `zP_dbl`, which B's `grind` activates but never instantiates (`tk_grind_readd`), and `zLow` (`tk_inst_readd`).
# Only `tk_grind_drop_*` attribute A's declarations: an instance entry Z writes for one is in the closure's table digest
# (rule closure-changed), and B looks up each grind theorem it activates by name, so Z's state-1 entry for one of A's
# compiles B by that name (rule resolved-changed), whatever B's reads select.
# FIELD VALUE: B's decision site has VALUE in FIELD, except on the base, which decides without the keys
tk_site() { [ "${TREEKEYS_BASE:-}" = 1 ] || [ "$(rd_site "$1")" = "$2" ]; }
tk_grind_drop_hit_s0() {
  rd_package; tk_a; printf 'theorem gP_eq (n : Nat) : gP n = n := by unfold gP; rfl\n' >> T/A.lean
  tk_z 'attribute [grind =] gP_eq'; tk_b grind 'gP 3 = 3'
}
tk_grind_drop_hit_s1() { tk_z ''; }
tk_grind_drop_hit_c_check() { tk_reason; rd_compiled && rd_message 1 0 && rd_message 2 && tk_site rule read-tree; }
tk_grind_drop_other_s0() {
  rd_package; tk_grind_a; printf 'theorem gR_eq (n : Nat) : gR n = n := by unfold gR; rfl\n' >> T/A.lean
  tk_z 'attribute [grind =] gR_eq'; tk_b grind 'gP 3 = 3'
}
tk_grind_drop_other_s1() { tk_z ''; }
tk_grind_drop_other_c_check() { tk_reason; tk_keep && rd_message 1; }
tk_grind_zdbl=$'@[grind =] theorem zP_dbl (n : Nat) : gP (gP n) = gP n := by unfold gP; rfl\nattribute [-grind] zP_dbl'
tk_grind_readd_s0() { rd_package; tk_grind_a; tk_z "$tk_grind_zdbl"; tk_b grind 'gP 3 = 3'; }
tk_grind_readd_s1() { tk_z "$tk_grind_zdbl"$'\nattribute [grind =] zP_dbl'; }
tk_grind_readd_c_check() { tk_reason; rd_built && rd_message 1 && tk_site rule read-tree; }
tk_inst_zlow='@[reducible] def zLow : MyC Nat := ⟨9⟩'
tk_inst_zstr='@[reducible] def zStr : MyC String := ⟨5⟩'
tk_inst_drop_hit_s0() { tk_inst_files 'MyC.v (α := Nat)' "$tk_inst_zlow"$'\nattribute [instance low] zLow'; }
tk_inst_drop_hit_s1() { tk_z "$tk_inst_zlow"; }
tk_inst_drop_hit_c_check() { tk_reason; rd_built && rd_message 1 && tk_site rule read-tree; }
tk_inst_drop_other_s0() { tk_inst_files 'MyC.v (α := Nat)' "$tk_inst_zstr"$'\nattribute [instance] zStr'; }
tk_inst_drop_other_s1() { tk_z "$tk_inst_zstr"; }
tk_inst_drop_other_c_check() { tk_reason; tk_keep && rd_message 1; }
tk_inst_readd_z=$'\nattribute [instance low] zLow\nattribute [-instance] zLow'
tk_inst_readd_s0() { tk_inst_files 'MyC.v (α := Nat)' "$tk_inst_zlow$tk_inst_readd_z"; }
tk_inst_readd_s1() { tk_z "$tk_inst_zlow$tk_inst_readd_z"$'\nattribute [instance low] zLow'; }
tk_inst_readd_c_check() { tk_reason; rd_built && rd_message 1 && tk_site rule read-tree; }

# An opened scope that already holds an entry gains one: B opens `N`, where A's scoped `myQ_eq` closes B's goal in
# state 0, and Z adds a second scoped lemma to `N`. Scoped entries get no keys (`IndexedExtension.keys`), so the entries
# of a namespace B opened are read whole (rule read-scopes, cause not-keyed): B compiles for a lemma its query of
# `myQ 3` returns, of higher priority, which rewrites to `myH 3` and leaves B's goal open (`tk_scope_grow_hit`), and for
# one under `myH`, which B's queries never meet (`tk_scope_grow_other`).
tk_scope_grow_s0() {
  rd_package; tk_a; tk_scope_z ''; tk_b simp 'myQ 3 = 3' 'open N'
  printf 'namespace N\n@[scoped simp] theorem myQ_eq (n : Nat) : myQ n = n := rfl\nend N\n' >> T/A.lean
}
tk_scope_read() { tk_site rule read-scopes && tk_site cause not-keyed; }
tk_scope_grow_hit_s0() { tk_scope_grow_s0; }
tk_scope_grow_hit_s1() { tk_scope_z '@[scoped simp high] theorem myQ_h (n : Nat) : myQ n = myH n := rfl'; }
tk_scope_grow_hit_c_check() { tk_reason; rd_compiled && rd_message 1 0 && rd_message 2 && tk_scope_read; }
tk_scope_grow_other_s0() { tk_scope_grow_s0; }
tk_scope_grow_other_s1() { tk_scope_z '@[scoped simp] theorem myH_eq (n : Nat) : myH n = n := rfl'; }
tk_scope_grow_other_c_check() { tk_reason; rd_built && rd_message 1 && tk_scope_read; }

# A walk of the simp set's `toUnfold` (`tk_simp_walk_unfold`) or `erased` (`tk_simp_walk_erased`), like that of its
# `lemmaNames` (`tk_simp_direct`), reads the set whole: `tk_simp_other`'s change, which neither the walk nor B's `simp`
# meets, compiles B, for the cause public-getter.
tk_simp_walk_s0() { # FIELD
  tk_files simp 'myF (myG 3) = 3'
  sed -i '1i import Lean' T/B.lean
  printf 'open Lean Meta in\n#eval show CoreM Unit from do\n  logInfo m!"%s {(← getSimpTheorems).%s.toList.length}"\n' \
    "$1" "$1" >> T/B.lean
}
tk_simp_walk_c_check() { # FIELD
  tk_reason; rd_built && rd_message 1 && rd_message "$1 [0-9]+" && tk_site cause public-getter
}
tk_simp_walk_unfold_s0() { tk_simp_walk_s0 toUnfold; }
tk_simp_walk_unfold_s1() { tk_simp_other_s1; }
tk_simp_walk_unfold_c_check() { tk_simp_walk_c_check toUnfold; }
tk_simp_walk_erased_s0() { tk_simp_walk_s0 erased; }
tk_simp_walk_erased_s1() { tk_simp_other_s1; }
tk_simp_walk_erased_c_check() { tk_simp_walk_c_check erased; }
