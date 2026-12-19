module

public import SplitMod.CodegenUse

/-! A plain importer of a module whose code generation is postponed because it imports a split
module: its `.olean` holds no code generation data either. -/

public def revThrice (xs : List Nat) : List Nat := revAll (revTwice xs)
