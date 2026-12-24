#!/usr/bin/env bash
# The statement-and-value cases of the fault suite (slice s5h, run by `harness.sh` through `s5h/test.sh`): a read of a
# constant's statement asks `const n sig`, an unfolding of its value asks `const n value`, and the axioms a dependent's
# own declarations take from it ask `entry Lean.exportedAxiomsExt n`. `T.A` changes; `T.B` imports it, `T.C` imports
# `T.B`.
s5h_cases="sg_proof sg_stmt sg_axioms sg_unfold sg_mention sg_irreducible"

# `A` with the lines `$@` in namespace `T`.
sg_a() { uf_w T/A.lean 'namespace T' "$@" 'end T'; }
# The package: library `T`, `A` with the lines `$@`, `B` with the body `$SG_B`, `C` with the body `$SG_C`.
sg_files() {
  uf_lib
  uf_w T/B.lean 'import T.A' 'namespace T' "$SG_B" 'end T'
  uf_w T/C.lean 'import T.B' 'namespace T' "$SG_C" 'end T'
  uf_w T.lean 'import T.C'
  sg_a "$@"
}
sg_thm='theorem tA : 2 + 2 = 4 := rfl'

# Planted: A's theorem keeps its statement and gets another proof, neither of which uses an axiom. B's theorem only
# names it and C's only names B's: both keep, and their outputs equal a clean build's, which holds only if nothing of
# the proof reaches them.
sg_proof_s0() { SG_B='theorem tB : 2 + 2 = 4 := tA' SG_C='theorem tC : 2 + 2 = 4 := tB' sg_files "$sg_thm"; }
sg_proof_s1() { sg_a 'theorem tA : 2 + 2 = 4 := by decide'; }
sg_proof_check() { uf_expect T.B keep; uf_expect T.C keep; }

# Its compile twin: A's theorem changes its statement, which B's proof uses: B compiles on the statement.
sg_stmt_s0() { SG_B='theorem tB : True := by have := tA; trivial' SG_C='theorem tC : True := tB' sg_files "$sg_thm"; }
sg_stmt_s1() { sg_a 'theorem tA : 2 + 2 = 4 ∧ True := ⟨rfl, trivial⟩'; }
sg_stmt_check() { uf_expect T.B compile question '^const T\.tA sig( |$)'; }
sg_stmt_obs=T.B

# A's theorem keeps its statement and gets a proof that uses `Classical.choice`: B's theorem, which names it, now
# depends on that axiom too, so B's stored axioms change and B compiles on A's stored axioms of the theorem.
sg_axioms_s0() { SG_B='theorem tB : 2 + 2 = 4 := tA' SG_C='theorem tC : 2 + 2 = 4 := tB' sg_files "$sg_thm"; }
sg_axioms_s1() { sg_a 'theorem tA : 2 + 2 = 4 := Classical.byContradiction fun h => h rfl'; }
sg_axioms_check() { uf_expect T.B compile question '^entry Lean\.exportedAxiomsExt T\.tA( |$)'; }
sg_axioms_obs=T.B

# A definition's body changes, and B's `decide` and `#reduce` unfold it: B compiles on the value, and prints 4.
sg_def0='def myK : Nat := 3'
sg_def1='def myK : Nat := 4'
sg_unfold_s0() {
  SG_B=$'example : myK < 10 := by decide\n#reduce myK' SG_C='theorem tC : True := trivial' sg_files "$sg_def0"
}
sg_unfold_s1() { sg_a "$sg_def1"; }
sg_unfold_check() { uf_expect T.B compile question '^const T\.myK value( |$)'; }
sg_unfold_obs=T.B

# The same body change, while B names the definition only in a statement and never unfolds it: B and C keep.
sg_mention_s0() {
  SG_B='theorem bM (h : myK = 3) : myK = 3 := h' SG_C='theorem cM (h : myK = 3) : myK = 3 := bM h' sg_files "$sg_def0"
}
sg_mention_s1() { sg_a "$sg_def1"; }
sg_mention_check() { uf_expect T.B keep; uf_expect T.C keep; }

# An irreducible definition's body changes. B's `exact rfl` asks to unfold it and is refused, so B's proof is `h`, and
# B never reads the value: B and C keep.
sg_irreducible_s0() {
  SG_B='theorem bI (h : myI = 5) : myI = 5 := by first | exact rfl | exact h' \
    SG_C='theorem cI (h : myI = 5) : myI = 5 := bI h' sg_files '@[irreducible] def myI : Nat := 5'
}
sg_irreducible_s1() { sg_a '@[irreducible] def myI : Nat := 6'; }
sg_irreducible_check() { uf_expect T.B keep; uf_expect T.C keep; }
