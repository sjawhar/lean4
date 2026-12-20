module

public import SplitMod.EvalSplit

/-! A plain importer that compiles and evaluates code using a definition of a split module's public
file, as it can when the module is not split. -/

@[expose] public section

def evalCount2 : Nat := evalCount + 1

#guard evalCount2 = 4

end
