module

/-! Unsplit twin of the split module `SplitMod.MetaLateCsimp` (its public and private files in one) for the split-versus-unsplit check (`run_test.sh`). -/

public section

meta def sumKeepM (xs : List Nat) : Nat := xs.foldl (· + ·) 0

meta def sumOwnM (xs : List Nat) : Nat := (xs.map id).foldl (· + ·) 0

@[noinline] meta def totalM (xs : List Nat) : Nat := sumKeepM xs

@[csimp] theorem sumKeepM_eq_sumOwnM : @sumKeepM = @sumOwnM := by
  funext xs; simp [sumKeepM, sumOwnM]

theorem metaLateCsimp_split : True := trivial

end
