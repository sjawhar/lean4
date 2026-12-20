module

public section

/-! Unsplit twin of the split module `SplitMod.BinderPostponed` (its public and private files in one) for the split-versus-unsplit check (`run_test.sh`). -/

structure PS where
  m : Nat

theorem pairwiseLam {W : List PS} (h : W.Pairwise (fun a b => b.m = a.m)) : True := trivial

theorem coeSubset (n : Nat) (E : List Int) (h : [↑n] ⊆ E) : True := trivial

end
