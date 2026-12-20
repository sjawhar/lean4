module

/-! A split module whose `meta` definition `totalM`, compiled during elaboration, calls `sumKeepM`,
which a later `@[csimp]` theorem replaces by `sumOwnM`, which takes its argument owned. Without the
split, `totalM` is compiled once, at its declaration, and takes its list borrowed, in the code a plain
importer runs (`SplitMod.MetaLateCsimpUse`) and in the `.ir` an `import all` importer runs
(`SplitMod.MetaLateCsimpAll`). -/

public section

meta def sumKeepM (xs : List Nat) : Nat := xs.foldl (· + ·) 0

meta def sumOwnM (xs : List Nat) : Nat := (xs.map id).foldl (· + ·) 0

@[noinline] meta def totalM (xs : List Nat) : Nat := sumKeepM xs

@[csimp] theorem sumKeepM_eq_sumOwnM : @sumKeepM = @sumOwnM := by
  funext xs; simp [sumKeepM, sumOwnM]

theorem metaLateCsimp_split : True

end
