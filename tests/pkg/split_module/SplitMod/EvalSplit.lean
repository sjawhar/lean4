module

public import SplitMod.EvalBase

/-! A split module with a definition of its public file, which an importer evaluates. -/

@[expose] public section

def evalCount : Nat := evalBase

theorem evalCount_eq : evalCount = 3

end
