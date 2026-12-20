module

public import ReExp

/-! A plain importer of `ReExp` that calls a function of the split module that `ReExp` re-exports:
it must postpone its code generation, although `ReExp` does not. -/

public def revBack (xs : List Nat) : List Nat := revAll (revAll xs) ++ [reExpTag]
