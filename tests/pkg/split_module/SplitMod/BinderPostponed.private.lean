module

/-! Supplies the deferred theorems with their binders only. -/

theorem pairwiseLam {W : List PS} (h : W.Pairwise (fun a b => b.m = a.m)) := trivial

theorem coeSubset (n : Nat) (E : List Int) (h : [↑n] ⊆ E) := trivial
