module

public import Std.Tactic.BVDecide

/-! Unsplit twin of the split module `SplitMod.Codegen` (its public and private files in one) for the split-versus-unsplit check (`run_test.sh`). -/

public def revAll (xs : List Nat) : List Nat := xs.reverse

public theorem andSelf (x : BitVec 8) : x &&& x = x := by bv_decide
