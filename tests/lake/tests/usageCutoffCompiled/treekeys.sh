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
tk_root_simponly_c_check() { tk_reason; rd_kept && rd_message 2 && rd_message 1; }
tk_root_simproc_a() {
  tk_a
  printf '@[simp] theorem myQ_zero : myQ 0 = 0 := rfl\n@[simp] theorem myQ_one : myQ 1 = 1 := rfl\n' >> T/A.lean
}
tk_root_simproc_s0() { rd_package; tk_root_simproc_a; tk_z ''; tk_b simp 'myQ (myG 3) = 3'; }
tk_root_simproc_s1() { tk_z '@[simp] theorem myQ_two : myQ 2 = 2 := rfl'; }
tk_root_simproc_c_check() { tk_reason; rd_kept && rd_message 2; }
