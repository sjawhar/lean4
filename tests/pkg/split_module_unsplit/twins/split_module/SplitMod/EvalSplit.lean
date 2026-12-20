module

public import SplitMod.EvalBase

/-! Unsplit twin of the split module `SplitMod.EvalSplit` (its public and private files in one) for the split-versus-unsplit check (`run_test.sh`). -/

@[expose] public section

def evalCount : Nat := evalBase

theorem evalCount_eq : evalCount = 3 := by decide

end
