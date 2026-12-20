module

public section

/-! Deferred theorems whose binder types postpone part of their elaboration: an untyped `fun`,
whose binder types come from `W`'s type, and a coercion, whose target comes from `E`'s type. The
private file supplies them with their binders only. -/

structure PS where
  m : Nat

theorem pairwiseLam {W : List PS} (h : W.Pairwise (fun a b => b.m = a.m)) : True

theorem coeSubset (n : Nat) (E : List Int) (h : [↑n] ⊆ E) : True

end
