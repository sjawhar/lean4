module

/-! A module that postpones its code generation (`compiler.postponeCompile`): `#eval` compiles
`total` for good, before a later `@[csimp]` theorem replaces the function it calls by one that takes
its argument owned; `leanir` compiles `total` with the replacement, so the two compiles disagree on
how `total` takes its argument and the build fails. -/

@[expose] public section

def sumKeep (xs : List Nat) : Nat := xs.foldl (· + ·) 0

def sumOwn (xs : List Nat) : Nat := (xs.map id).foldl (· + ·) 0

def total (xs : List Nat) : Nat := sumKeep xs

/-- info: 6 -/
#guard_msgs in
#eval total [1, 2, 3]

@[csimp] theorem sumKeep_eq_sumOwn : @sumKeep = @sumOwn := by
  funext xs; simp [sumKeep, sumOwn]

end
