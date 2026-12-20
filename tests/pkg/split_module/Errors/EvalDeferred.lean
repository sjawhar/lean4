module

public import SplitMod.Codegen

/-! A plain importer evaluates a deferred definition of a split module, whose code the private file
supplies after this module's elaboration: the evaluation fails with an error naming the declaration
and its module. -/

def revBoth (xs : List Nat) : List Nat := revAll xs

#eval revBoth [1, 2]
