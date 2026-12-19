module

/-! A split module whose definition `total`, compiled during elaboration, calls `sumKeep`, which a
later `@[csimp]` theorem replaces by `sumOwn`, which takes its argument owned. `leanir` compiles
`total` with the replacement, so its code takes the list owned where the code compiled during
elaboration, which importers compiled against, borrows it: the build fails. -/

@[expose] public section

def sumKeep (xs : List Nat) : Nat := xs.foldl (· + ·) 0

def sumOwn (xs : List Nat) : Nat := (xs.map id).foldl (· + ·) 0

def total (xs : List Nat) : Nat := sumKeep xs

@[csimp] theorem sumKeep_eq_sumOwn : @sumKeep = @sumOwn := by
  funext xs; simp [sumKeep, sumOwn]

theorem lateCsimp_split : True

end
