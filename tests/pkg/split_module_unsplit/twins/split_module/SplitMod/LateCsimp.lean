module

/-! Unsplit twin of the split module `SplitMod.LateCsimp` (its public and private files in one) for the split-versus-unsplit check (`run_test.sh`). -/

@[expose] public section

def sumKeep (xs : List Nat) : Nat := xs.foldl (· + ·) 0

def sumOwn (xs : List Nat) : Nat := (xs.map id).foldl (· + ·) 0

def total (xs : List Nat) : Nat := sumKeep xs

@[csimp] theorem sumKeep_eq_sumOwn : @sumKeep = @sumOwn := by
  funext xs; simp [sumKeep, sumOwn]

theorem lateCsimp_split : True := trivial

end
