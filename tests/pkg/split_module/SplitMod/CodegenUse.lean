module

public import SplitMod.Codegen

/-! A plain importer that calls a function of a split module: it is elaborated with the `.olean` of
`SplitMod.Codegen` alone, which holds no code generation data of the split module. -/

public def revTwice (xs : List Nat) : List Nat := revAll (revAll xs)
